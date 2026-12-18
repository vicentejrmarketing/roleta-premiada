-- Excluir roletas (lojas) e campanhas pelo painel do marketing.
-- Para evitar acidentes, a exclusão só acontece se o nome digitado for igual ao nome da loja/campanha.

-- Loja: apaga a loja, os prêmios dela e os leads dela (a planilha deve ser baixada antes).
create or replace function public.rede_m_delete_loja(p_pin text, p_loja_id int, p_confirma text)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin); l record; n int;
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  select * into l from rede.lojas where id = p_loja_id;
  if not found then return jsonb_build_object('error', 'loja'); end if;
  if lower(trim(coalesce(p_confirma, ''))) <> lower(trim(l.nome)) then return jsonb_build_object('error', 'confirma'); end if;
  delete from rede.participants where loja_id = l.id;
  get diagnostics n = row_count;
  delete from rede.lojas where id = l.id;  -- os prêmios da loja (loja_premios) saem junto
  return jsonb_build_object('ok', true, 'leads', n);
end $$;

-- Campanha: as lojas que rodavam a campanha ficam "sem campanha"; os leads continuam (sem o nome da campanha).
create or replace function public.rede_m_delete_campanha(p_pin text, p_campanha_id int, p_confirma text)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare st text := rede.is_master(p_pin); c record; n int;
begin
  if st <> 'ok' then return jsonb_build_object('error', st); end if;
  select * into c from rede.campanhas where id = p_campanha_id;
  if not found then return jsonb_build_object('error', 'campanha'); end if;
  if lower(trim(coalesce(p_confirma, ''))) <> lower(trim(c.nome)) then return jsonb_build_object('error', 'confirma'); end if;
  select count(*) into n from rede.lojas where campanha_id = c.id;
  delete from rede.campanhas where id = c.id;
  return jsonb_build_object('ok', true, 'lojas', n);
end $$;

revoke execute on function public.rede_m_delete_loja(text, int, text), public.rede_m_delete_campanha(text, int, text) from public;
grant execute on function public.rede_m_delete_loja(text, int, text), public.rede_m_delete_campanha(text, int, text) to anon, authenticated;
