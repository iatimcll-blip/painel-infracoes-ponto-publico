-- ============================================================================
-- Gerenciador de usuários: quem vê quais menus + Escala 5X2 restrita no servidor
--
-- Pedido do usuário (2026-12-16): "Escala 5x2 só pode ser visto pelo Admin; colocar um gerenciador
-- de usuários onde o admin define quem vê quais menus".
--
--   painel_menus            -> 1 linha com a configuração (sem policy: só as funções abaixo leem)
--       padrao   = menus de quem NÃO entrou com login (Usuário Padrão)
--       ga       = menus de todos os GAs que não têm ajuste próprio
--       usuarios = ajustes individuais {"login em minúsculas": ["menu", ...]}
--     Admin sempre vê tudo.
--   painel_menus_ler        -> menus de quem chama; para Admin, também a configuração e os usuários
--   painel_menus_salvar     -> só Admin
--   escala5x2_ler           -> a Escala 5X2 deixa de ter leitura pública: só Admin ou quem tiver o
--                              menu liberado (GA recebe só a própria área + a fatia geral)
--   escala5x2_salvar        -> GA também precisa ter o menu liberado para gravar
--
-- Os demais menus são escondidos só na tela (as tabelas deles continuam com leitura pública).
--
-- Idempotente. Rode isto inteiro de uma vez no SQL Editor do Supabase (projeto ymltjceiviyadckxzbxw).
-- Requer supabase_usuarios_sync.sql, supabase_fotos_justificativas.sql e supabase_escala5x2.sql.
-- ============================================================================

begin;

create table if not exists public.painel_menus (
  id int primary key default 1 check (id = 1),
  config jsonb not null,
  autor text,
  atualizado_em timestamptz not null default now()
);
alter table public.painel_menus enable row level security;
-- de propósito: NENHUMA policy.
insert into public.painel_menus (id, config) values (1,
  '{"padrao":["infracoes","bh","dsr","feriado","apresentacao"],"ga":["infracoes","bh","dsr","feriado","apresentacao"],"usuarios":{}}'::jsonb)
on conflict (id) do nothing;

-- interna: lista de menus de um login (não é exposta para a API)
create or replace function public.painel_menus_de(p_role text, p_username text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case
    when p_role = 'admin' then '["infracoes","bh","dsr","feriado","apresentacao","escala5x2"]'::jsonb
    when p_role = 'ga' then coalesce(config->'usuarios'->lower(p_username), config->'ga', '[]'::jsonb)
    else coalesce(config->'padrao', '[]'::jsonb)
  end from painel_menus where id = 1;
$$;
revoke all on function public.painel_menus_de(text, text) from public, anon, authenticated;

create or replace function public.painel_menus_ler(p_token text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  s record;
  r jsonb;
begin
  select * into s from painel_sessoes where token = p_token and expira_em > now();
  if not found then
    return jsonb_build_object('ok', true, 'role', null, 'menus', painel_menus_de(null, null));
  end if;
  r := jsonb_build_object('ok', true, 'role', s.role, 'menus', painel_menus_de(s.role, s.username));
  if s.role = 'admin' then
    r := r || jsonb_build_object(
      'config', (select config from painel_menus where id = 1),
      'usuarios', (select coalesce(jsonb_agg(jsonb_build_object('username', username, 'role', role, 'ga_nome', ga_nome) order by lower(username)), '[]'::jsonb) from painel_usuarios));
  end if;
  return r;
end;
$$;
revoke all on function public.painel_menus_ler(text) from public;
grant execute on function public.painel_menus_ler(text) to anon, authenticated;

create or replace function public.painel_menus_salvar(p_token text, p_config jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s record;
begin
  select * into s from painel_sessoes where token = p_token and expira_em > now();
  if not found then return jsonb_build_object('ok', false, 'erro', 'sessao'); end if;
  if s.role <> 'admin' then return jsonb_build_object('ok', false, 'erro', 'permissao'); end if;
  if jsonb_typeof(p_config->'padrao') is distinct from 'array'
     or jsonb_typeof(p_config->'ga') is distinct from 'array'
     or jsonb_typeof(p_config->'usuarios') is distinct from 'object' then
    return jsonb_build_object('ok', false, 'erro', 'formato');
  end if;
  insert into painel_menus (id, config, autor, atualizado_em)
  values (1, jsonb_build_object('padrao', p_config->'padrao', 'ga', p_config->'ga', 'usuarios', p_config->'usuarios'), s.username, now())
  on conflict (id) do update set config = excluded.config, autor = excluded.autor, atualizado_em = excluded.atualizado_em;
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.painel_menus_salvar(text, jsonb) from public;
grant execute on function public.painel_menus_salvar(text, jsonb) to anon, authenticated;

-- Escala 5X2: leitura só por token com permissão
create or replace function public.escala5x2_ler(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  s record;
begin
  select * into s from painel_sessoes where token = p_token and expira_em > now();
  if not found then return jsonb_build_object('ok', false, 'erro', 'sessao'); end if;
  if not (painel_menus_de(s.role, s.username) ? 'escala5x2') then
    return jsonb_build_object('ok', false, 'erro', 'permissao');
  end if;
  return jsonb_build_object('ok', true, 'linhas', (
    select coalesce(jsonb_agg(jsonb_build_object('chave', e.chave, 'dados', e.dados, 'autor', e.autor, 'atualizado_em', e.atualizado_em)), '[]'::jsonb)
    from escala5x2_estado e
    where s.role = 'admin' or e.chave = 'geral' or e.chave = 'ga:' || escala5x2_chave_nome(s.ga_nome)));
end;
$$;
revoke all on function public.escala5x2_ler(text) from public;
grant execute on function public.escala5x2_ler(text) to anon, authenticated;

drop policy if exists public_read on public.escala5x2_estado; -- acaba a leitura pública

-- igual à versão de supabase_escala5x2.sql + exigência do menu liberado
create or replace function public.escala5x2_salvar(p_token text, p_chave text, p_dados jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s record;
  agora timestamptz := now();
begin
  select * into s from painel_sessoes where token = p_token and expira_em > now();
  if not found then return jsonb_build_object('ok', false, 'erro', 'sessao'); end if;
  if p_chave is null or (p_chave <> 'geral' and p_chave not like 'ga:%') then
    return jsonb_build_object('ok', false, 'erro', 'chave');
  end if;
  if not (painel_menus_de(s.role, s.username) ? 'escala5x2') then
    return jsonb_build_object('ok', false, 'erro', 'permissao');
  end if;
  if s.role = 'ga' and p_chave <> 'ga:' || escala5x2_chave_nome(s.ga_nome) then
    return jsonb_build_object('ok', false, 'erro', 'permissao');
  end if;
  insert into escala5x2_estado (chave, dados, autor, atualizado_em)
  values (p_chave, coalesce(p_dados, '{}'::jsonb), s.username, agora)
  on conflict (chave) do update set dados = excluded.dados, autor = excluded.autor, atualizado_em = excluded.atualizado_em;
  return jsonb_build_object('ok', true, 'atualizado_em', agora);
end;
$$;
revoke all on function public.escala5x2_salvar(text, text, jsonb) from public;
grant execute on function public.escala5x2_salvar(text, text, jsonb) to anon, authenticated;

commit;

notify pgrst, 'reload schema';
