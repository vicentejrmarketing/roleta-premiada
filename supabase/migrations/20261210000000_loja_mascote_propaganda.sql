-- Cada loja escolhe se a roleta mostra o mascote animado e o vídeo de propaganda.
alter table rede.lojas
  add column if not exists mostra_mascote boolean not null default true,
  add column if not exists mostra_propaganda boolean not null default true;

create or replace function public.rede_get_config(p_loja text)
 returns jsonb language plpgsql stable security definer set search_path to ''
as $$
declare l record; c record; pr jsonb; st text := 'ok';
begin
  select * into l from rede.lojas where slug = lower(trim(coalesce(p_loja, '')));
  if not found or not l.ativo then return jsonb_build_object('status', 'loja', 'prizes', '[]'::jsonb); end if;
  select * into c from rede.campanhas where id = l.campanha_id;
  if not found then st := 'campanha';
  elsif (c.inicio is not null and rede.hoje() < c.inicio) or (c.fim is not null and rede.hoje() > c.fim) then st := 'periodo';
  end if;
  select coalesce(jsonb_agg(x || jsonb_build_object('esgotado', rede.esgotado(x)) order by i), '[]'::jsonb) into pr
    from rede.loja_premios lp, jsonb_array_elements(lp.premios) with ordinality a(x, i)
    where lp.loja_id = l.id and lp.campanha_id = l.campanha_id;
  return jsonb_build_object(
    'status', st, 'loja', jsonb_build_object('slug', l.slug, 'nome', l.nome),
    'campanha', case when c.id is null then null else jsonb_build_object('nome', c.nome, 'inicio', c.inicio, 'fim', c.fim) end,
    'prizes', coalesce(pr, '[]'::jsonb), 'whatsapp', l.whatsapp, 'validity', coalesce(c.validade, 7),
    'limit', l.limite_aparelho, 'edita_premios', l.edita_premios,
    'mascot', case when l.mostra_mascote then
      (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'mascote') end,
    'propaganda', case when l.mostra_propaganda then
      (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'propaganda') end,
    'music', jsonb_build_object(
       'fundo', (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'musica_fundo'),
       'premio', (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'musica_premio')));
end $$;

create or replace function public.rede_m_overview(p_pin text)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin);
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  return jsonb_build_object(
    'hoje', rede.hoje(),
    'lojas', coalesce((select jsonb_agg(jsonb_build_object(
        'id', l.id, 'slug', l.slug, 'nome', l.nome, 'whatsapp', l.whatsapp, 'ativo', l.ativo,
        'edita_premios', l.edita_premios, 'limite_aparelho', l.limite_aparelho, 'campanha_id', l.campanha_id,
        'mostra_mascote', l.mostra_mascote, 'mostra_propaganda', l.mostra_propaganda,
        'premios', coalesce((select lp.premios from rede.loja_premios lp where lp.loja_id = l.id and lp.campanha_id = l.campanha_id), '[]'::jsonb),
        'giros_hoje', (select count(*) from rede.participants p where p.loja_id = l.id and (p.created_at at time zone 'America/Sao_Paulo')::date = rede.hoje()),
        'giros_campanha', (select count(*) from rede.participants p where p.loja_id = l.id and p.campanha_id = l.campanha_id),
        'giros_total', (select count(*) from rede.participants p where p.loja_id = l.id),
        'ultimo_giro', (select max(p.created_at) from rede.participants p where p.loja_id = l.id)
      ) order by l.nome) from rede.lojas l), '[]'::jsonb),
    'campanhas', coalesce((select jsonb_agg(jsonb_build_object(
        'id', c.id, 'nome', c.nome, 'premios', c.premios, 'validade', c.validade, 'limite', c.limite,
        'inicio', c.inicio, 'fim', c.fim,
        'lojas', (select count(*) from rede.lojas l where l.campanha_id = c.id),
        'giros', (select count(*) from rede.participants p where p.campanha_id = c.id)
      ) order by c.id desc) from rede.campanhas c), '[]'::jsonb));
end $$;

create or replace function public.rede_m_save_loja(p_pin text, p_loja jsonb)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin); v_id int := nullif(p_loja->>'id', '')::int;
  v_slug text := lower(trim(coalesce(p_loja->>'slug', ''))); v_pin text := upper(trim(coalesce(p_loja->>'pin', '')));
  v_camp int := nullif(p_loja->>'campanha_id', '')::int; cp jsonb;
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  if v_slug !~ '^[a-z0-9][a-z0-9-]{1,39}$' or v_slug in ('admin', 'api', 'index', 'app') then return jsonb_build_object('error', 'slug'); end if;
  if length(trim(coalesce(p_loja->>'nome', ''))) < 2 then return jsonb_build_object('error', 'nome'); end if;
  if v_pin <> '' and v_pin !~ '^[A-Z0-9-]{4,20}$' then return jsonb_build_object('error', 'formato'); end if;
  if exists (select 1 from rede.lojas where slug = v_slug and id is distinct from v_id) then return jsonb_build_object('error', 'slug_usado'); end if;
  if v_camp is not null and not exists (select 1 from rede.campanhas where id = v_camp) then v_camp := null; end if;
  if v_id is null then
    if v_pin = '' then return jsonb_build_object('error', 'formato'); end if;
    insert into rede.lojas (slug, nome, whatsapp, pin_hash, edita_premios, limite_aparelho, ativo, campanha_id, mostra_mascote, mostra_propaganda)
    values (v_slug, trim(p_loja->>'nome'), left(regexp_replace(coalesce(p_loja->>'whatsapp', ''), '\D', '', 'g'), 15),
            extensions.crypt(v_pin, extensions.gen_salt('bf')), coalesce((p_loja->>'edita_premios')::boolean, false),
            coalesce((p_loja->>'limite_aparelho')::boolean, false), coalesce((p_loja->>'ativo')::boolean, true), v_camp,
            coalesce((p_loja->>'mostra_mascote')::boolean, true), coalesce((p_loja->>'mostra_propaganda')::boolean, true))
    returning id into v_id;
  else
    if not exists (select 1 from rede.lojas where id = v_id) then return jsonb_build_object('error', 'loja'); end if;
    update rede.lojas set slug = v_slug, nome = trim(p_loja->>'nome'),
      whatsapp = left(regexp_replace(coalesce(p_loja->>'whatsapp', ''), '\D', '', 'g'), 15),
      edita_premios = coalesce((p_loja->>'edita_premios')::boolean, edita_premios),
      limite_aparelho = coalesce((p_loja->>'limite_aparelho')::boolean, limite_aparelho),
      ativo = coalesce((p_loja->>'ativo')::boolean, ativo),
      mostra_mascote = coalesce((p_loja->>'mostra_mascote')::boolean, mostra_mascote),
      mostra_propaganda = coalesce((p_loja->>'mostra_propaganda')::boolean, mostra_propaganda),
      campanha_id = v_camp,
      pin_hash = case when v_pin <> '' then extensions.crypt(v_pin, extensions.gen_salt('bf')) else pin_hash end
    where id = v_id;
  end if;
  if v_camp is not null then
    select premios into cp from rede.campanhas where id = v_camp;
    insert into rede.loja_premios (loja_id, campanha_id, premios) values (v_id, v_camp, rede.merge_premios('[]', cp))
    on conflict do nothing;
  end if;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;
