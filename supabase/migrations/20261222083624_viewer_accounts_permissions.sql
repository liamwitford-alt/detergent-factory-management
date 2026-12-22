-- Viewer audit accounts, per-category read permissions, and username login mapping.
-- Generated migration filename by the official Supabase CLI.
begin;

alter table public.profiles
  add column if not exists is_active boolean not null default true;

alter table public.profiles
  drop constraint if exists profiles_role_check;

alter table public.profiles
  add constraint profiles_role_check
  check (role = any (array['pending'::text, 'admin'::text, 'owner'::text, 'viewer'::text]));

create table if not exists public.account_usernames (
  user_id uuid primary key references auth.users(id) on delete cascade,
  username text not null check (username = lower(username) and char_length(username) between 3 and 64),
  auth_email text not null,
  created_at timestamptz not null default now()
);

create unique index if not exists account_usernames_username_lower_uidx
  on public.account_usernames (lower(username));
create unique index if not exists account_usernames_auth_email_lower_uidx
  on public.account_usernames (lower(auth_email));

alter table public.account_usernames enable row level security;
revoke all on table public.account_usernames from public, anon, authenticated;
grant all on table public.account_usernames to service_role;

-- Preserve the current Admin and Owner credentials. Existing users can continue
-- signing in with their current email, or use the email's local part as username.
insert into public.account_usernames (user_id, username, auth_email)
select u.id, lower(split_part(u.email, '@', 1)), lower(u.email)
from auth.users u
join public.profiles p on p.id = u.id
where p.role in ('admin', 'owner')
  and u.email is not null
  and length(split_part(u.email, '@', 1)) between 3 and 64
on conflict (user_id) do update
set username = excluded.username,
    auth_email = excluded.auth_email;

create table if not exists public.viewer_permissions (
  user_id uuid not null references public.profiles(id) on delete cascade,
  category text not null check (category in ('employee_payroll', 'employee_advances', 'employee_private_records', 'financial_reports')),
  enabled boolean not null default false,
  updated_by uuid null references public.profiles(id) on delete set null,
  updated_at timestamptz not null default now(),
  primary key (user_id, category)
);

alter table public.viewer_permissions enable row level security;
revoke all on table public.viewer_permissions from public, anon;
grant select, insert, update, delete on table public.viewer_permissions to authenticated;
grant all on table public.viewer_permissions to service_role;

create or replace function public.has_factory_access()
returns boolean
language sql
stable
security definer
set search_path to ''
as $function$
  select exists (
    select 1
    from public.profiles p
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
    select 1
    from public.profiles p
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
    select 1
    from public.profiles p
    where p.id = auth.uid()
      and p.is_active = true
      and p.role in ('admin', 'owner', 'viewer')
  );
$function$;

create or replace function public.has_viewer_permission(p_category text)
returns boolean
language sql
stable
security definer
set search_path to ''
as $function$
  select exists (
    select 1
    from public.profiles p
    join public.viewer_permissions vp on vp.user_id = p.id
    where p.id = auth.uid()
      and p.role = 'viewer'
      and p.is_active = true
      and vp.category = p_category
      and vp.enabled = true
  );
$function$;

revoke all on function public.has_factory_access() from public, anon;
revoke all on function public.has_factory_admin_access() from public, anon;
revoke all on function public.has_factory_read_access() from public, anon;
revoke all on function public.has_viewer_permission(text) from public, anon;
grant execute on function public.has_factory_access() to authenticated, service_role;
grant execute on function public.has_factory_admin_access() to authenticated, service_role;
grant execute on function public.has_factory_read_access() to authenticated, service_role;
grant execute on function public.has_viewer_permission(text) to authenticated, service_role;

drop policy if exists viewer_permissions_admin_all on public.viewer_permissions;
create policy viewer_permissions_admin_all
  on public.viewer_permissions
  for all
  to authenticated
  using (public.has_factory_admin_access())
  with check (public.has_factory_admin_access());

drop policy if exists viewer_permissions_select_own on public.viewer_permissions;
create policy viewer_permissions_select_own
  on public.viewer_permissions
  for select
  to authenticated
  using (
    user_id = auth.uid()
    and exists (
      select 1 from public.profiles p
      where p.id = auth.uid()
        and p.role = 'viewer'
        and p.is_active = true
    )
  );

-- Replace the existing factory-only SELECT policies with read access.
-- Write policies are deliberately untouched and still require Admin/Owner.
do $migration$
declare
  pol record;
  category_name text;
  using_expression text;
begin
  for pol in
    select schemaname, tablename, policyname
    from pg_policies
    where schemaname = 'public'
      and cmd = 'SELECT'
      and qual = 'has_factory_access()'
  loop
    category_name := case
      when pol.tablename in (
        'employee_salary_agreements',
        'employee_payroll_adjustments',
        'employee_payments',
        'employee_production',
        'payroll_details',
        'payroll_periods'
      ) then 'employee_payroll'
      when pol.tablename in (
        'employees',
        'employee_attendance',
        'employee_documents',
        'employee_disciplinary_records',
        'employee_leave_balances',
        'employee_leave_requests',
        'employee_leave_transactions',
        'employee_shift_assignments',
        'employee_shifts'
      ) then 'employee_private_records'
      when pol.tablename in (
        'employee_advance_repayments',
        'employee_advances',
        'employee_loan_repayments',
        'employee_loans'
      ) then 'employee_advances'
      when pol.tablename in (
        'accounts',
        'audit_logs',
        'branch_transfer_settlements',
        'cash_bank_accounts',
        'cash_bank_transactions',
        'customer_account_transactions',
        'customer_product_prices',
        'expense_attachments',
        'expense_categories',
        'expense_payments',
        'expenses',
        'journal_entries',
        'journal_entry_lines',
        'product_price_history',
        'purchase_invoice_items',
        'purchase_invoices',
        'purchase_payments',
        'purchase_return_items',
        'purchase_returns',
        'sales_invoice_items',
        'sales_invoices',
        'sales_payments',
        'sales_return_items',
        'sales_returns',
        'supplier_account_transactions',
        'supplier_product_prices',
        'transportation_costs'
      ) then 'financial_reports'
      else null
    end;

    if category_name is null then
      using_expression := 'public.has_factory_read_access()';
    else
      using_expression := format(
        'public.has_factory_read_access() and (public.has_factory_access() or public.has_viewer_permission(%L))',
        category_name
      );
    end if;

    execute format('drop policy %I on %I.%I', pol.policyname, pol.schemaname, pol.tablename);
    execute format(
      'create policy %I on %I.%I for select to authenticated using (%s)',
      pol.policyname, pol.schemaname, pol.tablename, using_expression
    );
  end loop;
end;
$migration$;

commit;
