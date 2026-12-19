-- Marcas: a mesma roleta serve a várias marcas (Espaço do Celular / Quero Celular em amarelo, Quality Cell em laranja).
-- Cada marca tem nome, cor principal, logo e prefixo do código do prêmio; cada loja escolhe a sua marca.

create table if not exists rede.marcas (
  id serial primary key,
  nome text not null,
  cor text not null check (cor ~ '^#[0-9A-Fa-f]{6}$'),
  prefixo text not null check (prefixo ~ '^[A-Z0-9]{2,5}$'),
  logo_mime text,
  logo_b64 text,
  logo_at timestamptz,
  created_at timestamptz not null default now()
);
alter table rede.marcas enable row level security;

insert into rede.marcas (nome, cor, prefixo)
select * from (values ('Espaço do Celular', '#FFD400', 'EDC'), ('Quero Celular', '#FFD400', 'QRC'), ('Quality Cell', '#FF6A00', 'QC')) v(nome, cor, prefixo)
where not exists (select 1 from rede.marcas);

alter table rede.lojas add column if not exists marca_id int references rede.marcas(id);
update rede.lojas set marca_id = (select min(id) from rede.marcas) where marca_id is null;
alter table rede.lojas alter column marca_id set not null;

-- código do prêmio com o prefixo da marca (EDC-XXXXXX, QC-XXXXXX)
drop function if exists rede.gen_code();
create or replace function rede.gen_code(p_prefixo text default 'EDC')
 returns text language plpgsql set search_path to ''
as $$
declare c text;
begin
  loop
    c := coalesce(nullif(p_prefixo, ''), 'EDC') || '-' || (select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') from generate_series(1, 6));
    exit when not exists (select 1 from rede.participants p where p.code = c)
          and not exists (select 1 from roleta2.participants p where p.code = c);
  end loop;
  return c;
end $$;
revoke execute on function rede.gen_code(text) from public, anon, authenticated;

create or replace function public.rede_get_marca_logo(p_loja text)
 returns jsonb language sql stable security definer set search_path to ''
as $$
  select jsonb_build_object('mime', m.logo_mime, 'b64', m.logo_b64, 'v', (extract(epoch from m.logo_at) * 1000)::bigint::text)
  from rede.lojas l join rede.marcas m on m.id = l.marca_id
  where l.slug = lower(trim(coalesce(p_loja, ''))) and m.logo_b64 is not null
$$;

create or replace function public.rede_m_save_marca(p_pin text, p_m jsonb)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin); v_id int := nullif(p_m->>'id', '')::int;
  v_nome text := left(trim(coalesce(p_m->>'nome', '')), 40); v_cor text := upper(trim(coalesce(p_m->>'cor', '')));
  v_pre text := upper(trim(coalesce(p_m->>'prefixo', '')));
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  if length(v_nome) < 2 then return jsonb_build_object('error', 'nome'); end if;
  if v_cor !~ '^#[0-9A-F]{6}$' then return jsonb_build_object('error', 'cor'); end if;
  if v_pre !~ '^[A-Z0-9]{2,5}$' then return jsonb_build_object('error', 'prefixo'); end if;
  if v_id is null then
    insert into rede.marcas (nome, cor, prefixo) values (v_nome, v_cor, v_pre) returning id into v_id;
  else
    update rede.marcas set nome = v_nome, cor = v_cor, prefixo = v_pre where id = v_id;
    if not found then return jsonb_build_object('error', 'marca'); end if;
  end if;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

create or replace function public.rede_m_set_marca_logo(p_pin text, p_id int, p_mime text, p_b64 text)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin);
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  if p_b64 is null then
    update rede.marcas set logo_mime = null, logo_b64 = null, logo_at = now() where id = p_id;
    return jsonb_build_object('ok', true);
  end if;
  if p_mime not in ('image/png', 'image/jpeg', 'image/webp') then return jsonb_build_object('error', 'arquivo'); end if;
  if length(p_b64) > 700000 or p_b64 !~ '^[A-Za-z0-9+/=]+$' then return jsonb_build_object('error', 'tamanho'); end if;
  update rede.marcas set logo_mime = p_mime, logo_b64 = p_b64, logo_at = now() where id = p_id;
  if not found then return jsonb_build_object('error', 'marca'); end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.rede_m_delete_marca(p_pin text, p_id int)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin);
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  if exists (select 1 from rede.lojas where marca_id = p_id) then return jsonb_build_object('error', 'marca_em_uso'); end if;
  if (select count(*) from rede.marcas) <= 1 then return jsonb_build_object('error', 'ultima_marca'); end if;
  delete from rede.marcas where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.rede_get_config(p_loja text)
 returns jsonb language plpgsql stable security definer set search_path to ''
as $$
declare l record; c record; m record; pr jsonb; st text := 'ok';
begin
  select * into l from rede.lojas where slug = lower(trim(coalesce(p_loja, '')));
  if not found or not l.ativo then return jsonb_build_object('status', 'loja', 'prizes', '[]'::jsonb); end if;
  select * into m from rede.marcas where id = l.marca_id;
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
    'limit', l.limite_aparelho, 'edita_premios', l.edita_premios, 'campos', to_jsonb(l.campos),
    'marca', jsonb_build_object('id', m.id, 'nome', m.nome, 'cor', m.cor, 'prefixo', m.prefixo,
      'logo', case when m.logo_b64 is not null then (extract(epoch from m.logo_at) * 1000)::bigint::text end),
    'mascot', case when l.mostra_mascote then
      (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'mascote') end,
    'propaganda', case when l.mostra_propaganda then
      (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'propaganda') end,
    'music', jsonb_build_object(
       'fundo', (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'musica_fundo'),
       'premio', (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'musica_premio')));
end $$;

create or replace function public.rede_spin(p_loja text, p_name text default null, p_phone text default null,
                                            p_optin boolean default false, p_cpf text default null, p_cidade text default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare
  d text := rede.norm_phone(p_phone);
  v_cpf text := nullif(regexp_replace(coalesce(p_cpf, ''), '\D', '', 'g'), '');
  l record; c record; prev record; prz jsonb; total numeric; n int; r numeric; acc numeric := 0;
  chosen text; chosen_i int; el record; cd text; t timestamptz; pede_tel boolean; pede_cpf boolean; escopo text;
begin
  select * into l from rede.lojas where slug = lower(trim(coalesce(p_loja, '')));
  if not found or not l.ativo then return jsonb_build_object('error', 'loja'); end if;
  pede_tel := 'telefone' = any(l.campos); pede_cpf := 'cpf' = any(l.campos);
  if 'nome' = any(l.campos) and length(trim(coalesce(p_name, ''))) < 2 then return jsonb_build_object('error', 'nome'); end if;
  if pede_tel and (d is null or length(d) < 10 or length(d) > 11) then return jsonb_build_object('error', 'telefone'); end if;
  if pede_cpf and not rede.cpf_valido(v_cpf) then return jsonb_build_object('error', 'cpf'); end if;
  if 'cidade' = any(l.campos) and length(trim(coalesce(p_cidade, ''))) < 2 then return jsonb_build_object('error', 'cidade'); end if;
  if not pede_tel then d := null; end if;
  if not pede_cpf then v_cpf := null; end if;

  select * into c from rede.campanhas where id = l.campanha_id;
  if not found then return jsonb_build_object('error', 'campanha'); end if;
  if (c.inicio is not null and rede.hoje() < c.inicio) or (c.fim is not null and rede.hoje() > c.fim) then
    return jsonb_build_object('error', 'periodo');
  end if;

  if c.limite <> 'livre' then
    escopo := 'rede:' || c.id || ':' || case when c.limite = 'loja' then l.id::text else '*' end;
    if d is not null then perform pg_advisory_xact_lock(hashtext(escopo || ':t:' || d)); end if;
    if v_cpf is not null then perform pg_advisory_xact_lock(hashtext(escopo || ':c:' || v_cpf)); end if;
    select p.name, p.prize, p.code, p.created_at, (v_cpf is not null and p.cpf = v_cpf) as por_cpf into prev from rede.participants p
      where p.campanha_id = c.id and (c.limite = 'rede' or p.loja_id = l.id)
        and ((d is not null and p.phone_digits = d) or (v_cpf is not null and p.cpf = v_cpf))
      order by p.created_at limit 1;
    if found then
      return jsonb_build_object('error', 'repetido', 'por', case when prev.por_cpf then 'cpf' else 'telefone' end,
                                'name', prev.name, 'prize', prev.prize, 'code', prev.code, 'date', prev.created_at);
    end if;
  end if;

  select lp.premios into prz from rede.loja_premios lp where lp.loja_id = l.id and lp.campanha_id = c.id for update;
  if prz is null then return jsonb_build_object('error', 'config'); end if;
  select coalesce(sum(greatest(0, coalesce((x->>'weight')::numeric, 0))), 0), count(*) into total, n
    from jsonb_array_elements(prz) x
    where coalesce((x->>'active')::boolean, false) and length(trim(coalesce(x->>'label', ''))) > 0 and not rede.esgotado(x);
  if n < 1 then return jsonb_build_object('error', 'config'); end if;
  r := random() * total;
  for el in select x, (i - 1)::int as i from jsonb_array_elements(prz) with ordinality as a(x, i)
            where coalesce((x->>'active')::boolean, false) and length(trim(coalesce(x->>'label', ''))) > 0 and not rede.esgotado(x)
            order by i loop
    acc := acc + greatest(0, coalesce((el.x->>'weight')::numeric, 0));
    chosen := el.x->>'label'; chosen_i := el.i;
    exit when total > 0 and r < acc;
  end loop;
  if total <= 0 then
    select x->>'label', (i - 1)::int into chosen, chosen_i from jsonb_array_elements(prz) with ordinality a(x, i)
      where coalesce((x->>'active')::boolean, false) and length(trim(coalesce(x->>'label', ''))) > 0 and not rede.esgotado(x)
      order by random() limit 1;
  end if;

  update rede.loja_premios set premios = jsonb_set(premios, array[chosen_i::text, 'saidos'],
           to_jsonb(coalesce((premios->chosen_i->>'saidos')::int, 0) + 1))
    where loja_id = l.id and campanha_id = c.id;

  cd := rede.gen_code((select m.prefixo from rede.marcas m where m.id = l.marca_id));
  insert into rede.participants (loja_id, campanha_id, name, phone, phone_digits, cpf, cidade, prize, code, optin)
  values (l.id, c.id,
          case when 'nome' = any(l.campos) then left(trim(p_name), 60) end,
          case when pede_tel then left(trim(coalesce(p_phone, '')), 20) end, d, v_cpf,
          case when 'cidade' = any(l.campos) then left(trim(p_cidade), 60) end,
          chosen, cd, coalesce(p_optin, false) and pede_tel)
  returning created_at into t;
  return jsonb_build_object('ok', true, 'prize', chosen, 'code', cd, 'date', t);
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
        'mostra_mascote', l.mostra_mascote, 'mostra_propaganda', l.mostra_propaganda, 'campos', to_jsonb(l.campos), 'marca_id', l.marca_id,
        'premios', coalesce((select lp.premios from rede.loja_premios lp where lp.loja_id = l.id and lp.campanha_id = l.campanha_id), '[]'::jsonb),
        'giros_hoje', (select count(*) from rede.participants p where p.loja_id = l.id and (p.created_at at time zone 'America/Sao_Paulo')::date = rede.hoje()),
        'giros_campanha', (select count(*) from rede.participants p where p.loja_id = l.id and p.campanha_id = l.campanha_id),
        'giros_total', (select count(*) from rede.participants p where p.loja_id = l.id),
        'ultimo_giro', (select max(p.created_at) from rede.participants p where p.loja_id = l.id)
      ) order by l.nome) from rede.lojas l), '[]'::jsonb),
    'marcas', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'nome', m.nome, 'cor', m.cor, 'prefixo', m.prefixo,
        'logo', case when m.logo_b64 is not null then 'data:' || m.logo_mime || ';base64,' || m.logo_b64 end,
        'lojas', (select count(*) from rede.lojas l where l.marca_id = m.id)) order by m.id) from rede.marcas m), '[]'::jsonb),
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
  v_campos text[] := case when p_loja ? 'campos' then rede.norm_campos(p_loja->'campos') end;
  v_marca int := nullif(p_loja->>'marca_id', '')::int;
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  if v_slug !~ '^[a-z0-9][a-z0-9-]{1,39}$' or v_slug in ('admin', 'api', 'index', 'app') then return jsonb_build_object('error', 'slug'); end if;
  if length(trim(coalesce(p_loja->>'nome', ''))) < 2 then return jsonb_build_object('error', 'nome'); end if;
  if v_pin <> '' and v_pin !~ '^[A-Z0-9-]{4,20}$' then return jsonb_build_object('error', 'formato'); end if;
  if v_campos is not null and not (v_campos && array['telefone', 'cpf']) then return jsonb_build_object('error', 'campos'); end if;
  if exists (select 1 from rede.lojas where slug = v_slug and id is distinct from v_id) then return jsonb_build_object('error', 'slug_usado'); end if;
  if v_camp is not null and not exists (select 1 from rede.campanhas where id = v_camp) then v_camp := null; end if;
  if v_marca is not null and not exists (select 1 from rede.marcas where id = v_marca) then return jsonb_build_object('error', 'marca'); end if;
  if v_id is null then
    if v_pin = '' then return jsonb_build_object('error', 'formato'); end if;
    insert into rede.lojas (slug, nome, whatsapp, pin_hash, edita_premios, limite_aparelho, ativo, campanha_id, mostra_mascote, mostra_propaganda, campos, marca_id)
    values (v_slug, trim(p_loja->>'nome'), left(regexp_replace(coalesce(p_loja->>'whatsapp', ''), '\D', '', 'g'), 15),
            extensions.crypt(v_pin, extensions.gen_salt('bf')), coalesce((p_loja->>'edita_premios')::boolean, false),
            coalesce((p_loja->>'limite_aparelho')::boolean, false), coalesce((p_loja->>'ativo')::boolean, true), v_camp,
            coalesce((p_loja->>'mostra_mascote')::boolean, true), coalesce((p_loja->>'mostra_propaganda')::boolean, true),
            coalesce(v_campos, array['nome', 'telefone']), coalesce(v_marca, (select min(id) from rede.marcas)))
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
      campos = coalesce(v_campos, campos),
      marca_id = coalesce(v_marca, marca_id),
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

drop function if exists public.rede_m_leads(text, int, int, date, date);
create or replace function public.rede_m_leads(p_pin text, p_loja_id int, p_campanha_id int, p_desde date, p_ate date, p_marca_id int default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin);
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  return jsonb_build_object('rows', coalesce((
    select jsonb_agg(jsonb_build_object('loja', l.nome, 'marca', mk.nome, 'campanha', c.nome, 'name', coalesce(p.name, ''), 'phone', coalesce(p.phone, ''),
             'cpf', coalesce(p.cpf, ''), 'cidade', coalesce(p.cidade, ''),
             'prize', p.prize, 'code', p.code, 'optin', p.optin, 'date', p.created_at) order by p.created_at desc)
    from (select * from rede.participants p
          where (p_loja_id is null or p.loja_id = p_loja_id)
            and (p_marca_id is null or p.loja_id in (select x.id from rede.lojas x where x.marca_id = p_marca_id)) and (p_campanha_id is null or p.campanha_id = p_campanha_id)
            and (p_desde is null or (p.created_at at time zone 'America/Sao_Paulo')::date >= p_desde)
            and (p_ate is null or (p.created_at at time zone 'America/Sao_Paulo')::date <= p_ate)
          order by p.created_at desc limit 20000) p
    join rede.lojas l on l.id = p.loja_id left join rede.marcas mk on mk.id = l.marca_id left join rede.campanhas c on c.id = p.campanha_id), '[]'::jsonb));
end $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('rede_get_marca_logo', 'rede_m_save_marca', 'rede_m_set_marca_logo', 'rede_m_delete_marca', 'rede_m_leads') loop
    execute format('revoke execute on function %s from public', f.sig);
    execute format('grant execute on function %s to anon, authenticated', f.sig);
  end loop;
end $$;
