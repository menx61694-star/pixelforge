-- Security hardening: keep the Firebase role-check helper outside PostgREST's exposed public schema.
-- Existing RLS policies retain their function dependency when PostgreSQL moves the function OID.
begin;

create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to anon, authenticated, service_role;

do $migration$
begin
  if to_regprocedure('public.pixel_forge_has_permission(text)') is not null
     and to_regprocedure('private.pixel_forge_has_permission(text)') is null then
    alter function public.pixel_forge_has_permission(text) set schema private;
  end if;
end;
$migration$;

revoke all on function private.pixel_forge_has_permission(text) from public, anon, authenticated;
grant execute on function private.pixel_forge_has_permission(text) to anon, authenticated, service_role;

-- Keep the service-role-only helper valid after moving its dependency.
create or replace function public.pixel_forge_user_can_manage(p_target_uid text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.pixel_forge_has_permission('users.manage')
    and p_target_uid <> '5PcOkyDEcNc1puSeB2lQ6dLFVOF2';
$$;

revoke all on function public.pixel_forge_user_can_manage(text) from public, anon, authenticated;
grant execute on function public.pixel_forge_user_can_manage(text) to service_role;

commit;
