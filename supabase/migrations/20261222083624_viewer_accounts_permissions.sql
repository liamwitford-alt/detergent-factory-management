-- Read-only Viewer role. Viewers can read every factory record; all write policies
-- and write RPC guards remain restricted to the existing Admin/Owner roles.
begin;

alter table public.profiles
  add column if not exists is_active boolean not null default true;

alter table public.profiles
  drop constraint if exists profiles_role_check;

alter table public.profiles
  add constraint profiles_role_check
  check (role = any (array['pending'::text, 'admin'::text, 'owner'::text, 'viewer'::text]));

create or replace function public.has_factory_access()
returns boolean
language sql
stable
security definer
set search_path to ''
as $function$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid()
      and p.is_active = true
      and p.role in ('admin', 'owner')
  );
$function$;

create or replace function public.has_factory_admin_access()
returns boolean
language sql
stable
security definer
set search_path to ''
as $function$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid()
      and p.is_active = true
      and p.role = 'admin'
  );
$function$;

create or replace function public.has_factory_read_access()
returns boolean
language sql
stable
security definer
set search_path to ''
as $function$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid()
      and p.is_active = true
      and p.role in ('admin', 'owner', 'viewer')
  );
$function$;

revoke all on function public.has_factory_access() from public, anon;
revoke all on function public.has_factory_admin_access() from public, anon;
revoke all on function public.has_factory_read_access() from public, anon;
grant execute on function public.has_factory_access() to authenticated, service_role;
grant execute on function public.has_factory_admin_access() to authenticated, service_role;
grant execute on function public.has_factory_read_access() to authenticated, service_role;

-- Expand only SELECT policies. INSERT/UPDATE/DELETE/ALL policies and write RPC
-- authorization checks still call has_factory_access()/has_factory_admin_access().
do $migration$
declare
  pol record;
begin
  for pol in
    select schemaname, tablename, policyname
    from pg_policies
    where schemaname = 'public'
      and cmd = 'SELECT'
      and qual = 'has_factory_access()'
  loop
    execute format('drop policy %I on %I.%I', pol.policyname, pol.schemaname, pol.tablename);
    execute format(
      'create policy %I on %I.%I for select to authenticated using (public.has_factory_read_access())',
      pol.policyname, pol.schemaname, pol.tablename
    );
  end loop;
end;
$migration$;

commit;
