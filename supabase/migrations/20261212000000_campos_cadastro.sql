-- Cada loja escolhe o que o cliente precisa preencher para girar: nome, telefone, CPF, cidade.
-- O bloqueio de "1 giro por pessoa" usa o telefone e/ou o CPF (a loja precisa pedir pelo menos um dos dois).

alter table rede.lojas add column if not exists campos text[] not null default array['nome', 'telefone'];
alter table rede.lojas drop constraint if exists lojas_campos_check;
alter table rede.lojas add constraint lojas_campos_check
  check (campos <@ array['nome', 'telefone', 'cpf', 'cidade'] and campos && array['telefone', 'cpf']);

alter table rede.participants add column if not exists cpf text, add column if not exists cidade text;
create index if not exists participants_camp_cpf_idx on rede.participants (campanha_id, cpf);

-- CPF com 11 dígitos e dígitos verificadores corretos
create or replace function rede.cpf_valido(p text)
 returns boolean language plpgsql immutable set search_path to ''
as $$
declare d text := regexp_replace(coalesce(p, ''), '\D', '', 'g'); s int; r int; i int;
begin
  if length(d) <> 11 or d ~ '^(\d)\1{10}$' then return false; end if;
  s := 0; for i in 1..9 loop s := s + substr(d, i, 1)::int * (11 - i); end loop;
  r := (s * 10) % 11; if r = 10 then r := 0; end if;
  if r <> substr(d, 10, 1)::int then return false; end if;
  s := 0; for i in 1..10 loop s := s + substr(d, i, 1)::int * (12 - i); end loop;
  r := (s * 10) % 11; if r = 10 then r := 0; end if;
  return r = substr(d, 11, 1)::int;
end $$;

create or replace function rede.norm_campos(p jsonb)
 returns text[] language sql immutable set search_path to ''
as $$
  select array(select c from unnest(array['nome', 'telefone', 'cpf', 'cidade']) c
               where c in (select jsonb_array_elements_text(case when jsonb_typeof(p) = 'array' then p else '[]'::jsonb end)))
$$;

/* ---------- roleta ---------- */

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
    'limit', l.limite_aparelho, 'edita_premios', l.edita_premios, 'campos', to_jsonb(l.campos),
    'mascot', case when l.mostra_mascote then
      (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'mascote') end,
    'propaganda', case when l.mostra_propaganda then
      (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'propaganda') end,
    'music', jsonb_build_object(
       'fundo', (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'musica_fundo'),
       'premio', (select (extract(epoch from a.updated_at) * 1000)::bigint::text from rede.assets a where a.name = 'musica_premio')));
end $$;

drop function if exists public.rede_spin(text, text, text, boolean);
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

  cd := rede.gen_code();
  insert into rede.participants (loja_id, campanha_id, name, phone, phone_digits, cpf, cidade, prize, code, optin)
  values (l.id, c.id,
          case when 'nome' = any(l.campos) then left(trim(p_name), 60) end,
          case when pede_tel then left(trim(coalesce(p_phone, '')), 20) end, d, v_cpf,
          case when 'cidade' = any(l.campos) then left(trim(p_cidade), 60) end,
          chosen, cd, coalesce(p_optin, false) and pede_tel)
  returning created_at into t;
  return jsonb_build_object('ok', true, 'prize', chosen, 'code', cd, 'date', t);
end $$;

/* ---------- leads com CPF e cidade ---------- */

create or replace function public.rede_admin_participants(p_loja text, p_pin text)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare a record;
begin
  a := rede.auth(p_loja, p_pin);
  if a.papel not in ('master', 'loja') then return jsonb_build_object('error', a.papel); end if;
  return jsonb_build_object('rows', coalesce((
    select jsonb_agg(jsonb_build_object('name', coalesce(p.name, ''), 'phone', coalesce(p.phone, ''), 'cpf', coalesce(p.cpf, ''),
             'cidade', coalesce(p.cidade, ''), 'prize', p.prize, 'code', p.code, 'optin', p.optin, 'date', p.created_at, 'campanha', c.nome)
             order by p.created_at desc)
    from (select * from rede.participants where loja_id = a.loja_id order by created_at desc limit 10000) p
    left join rede.campanhas c on c.id = p.campanha_id), '[]'::jsonb));
end $$;

create or replace function public.rede_m_leads(p_pin text, p_loja_id int, p_campanha_id int, p_desde date, p_ate date)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin);
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  return jsonb_build_object('rows', coalesce((
    select jsonb_agg(jsonb_build_object('loja', l.nome, 'campanha', c.nome, 'name', coalesce(p.name, ''), 'phone', coalesce(p.phone, ''),
             'cpf', coalesce(p.cpf, ''), 'cidade', coalesce(p.cidade, ''),
             'prize', p.prize, 'code', p.code, 'optin', p.optin, 'date', p.created_at) order by p.created_at desc)
    from (select * from rede.participants p
          where (p_loja_id is null or p.loja_id = p_loja_id) and (p_campanha_id is null or p.campanha_id = p_campanha_id)
            and (p_desde is null or (p.created_at at time zone 'America/Sao_Paulo')::date >= p_desde)
            and (p_ate is null or (p.created_at at time zone 'America/Sao_Paulo')::date <= p_ate)
          order by p.created_at desc limit 20000) p
    join rede.lojas l on l.id = p.loja_id left join rede.campanhas c on c.id = p.campanha_id), '[]'::jsonb));
end $$;

/* ---------- painel do marketing: campos da loja ---------- */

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
        'mostra_mascote', l.mostra_mascote, 'mostra_propaganda', l.mostra_propaganda, 'campos', to_jsonb(l.campos),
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
  v_campos text[] := case when p_loja ? 'campos' then rede.norm_campos(p_loja->'campos') end;
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  if v_slug !~ '^[a-z0-9][a-z0-9-]{1,39}$' or v_slug in ('admin', 'api', 'index', 'app') then return jsonb_build_object('error', 'slug'); end if;
  if length(trim(coalesce(p_loja->>'nome', ''))) < 2 then return jsonb_build_object('error', 'nome'); end if;
  if v_pin <> '' and v_pin !~ '^[A-Z0-9-]{4,20}$' then return jsonb_build_object('error', 'formato'); end if;
  if v_campos is not null and not (v_campos && array['telefone', 'cpf']) then return jsonb_build_object('error', 'campos'); end if;
  if exists (select 1 from rede.lojas where slug = v_slug and id is distinct from v_id) then return jsonb_build_object('error', 'slug_usado'); end if;
  if v_camp is not null and not exists (select 1 from rede.campanhas where id = v_camp) then v_camp := null; end if;
  if v_id is null then
    if v_pin = '' then return jsonb_build_object('error', 'formato'); end if;
    insert into rede.lojas (slug, nome, whatsapp, pin_hash, edita_premios, limite_aparelho, ativo, campanha_id, mostra_mascote, mostra_propaganda, campos)
    values (v_slug, trim(p_loja->>'nome'), left(regexp_replace(coalesce(p_loja->>'whatsapp', ''), '\D', '', 'g'), 15),
            extensions.crypt(v_pin, extensions.gen_salt('bf')), coalesce((p_loja->>'edita_premios')::boolean, false),
            coalesce((p_loja->>'limite_aparelho')::boolean, false), coalesce((p_loja->>'ativo')::boolean, true), v_camp,
            coalesce((p_loja->>'mostra_mascote')::boolean, true), coalesce((p_loja->>'mostra_propaganda')::boolean, true),
            coalesce(v_campos, array['nome', 'telefone']))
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

revoke execute on function rede.cpf_valido(text), rede.norm_campos(jsonb) from public, anon, authenticated;
revoke execute on function public.rede_spin(text, text, text, boolean, text, text) from public;
grant execute on function public.rede_spin(text, text, text, boolean, text, text) to anon, authenticated;
