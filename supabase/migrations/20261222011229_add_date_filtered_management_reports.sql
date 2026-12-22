create or replace function public.get_branch_operating_summary(
  p_start_date date,
  p_end_date date
)
returns table (
  branch_id uuid, branch_code text, branch_name_ar text, branch_type text,
  external_sales numeric, sales_cogs numeric, operating_expenses numeric,
  transport_expenses numeric, internal_transfer_in_value numeric,
  internal_transfer_out_value numeric, internal_transfer_out_cost numeric,
  external_operating_result numeric, payroll_expenses numeric,
  unlinked_transport_expenses numeric
)
language sql stable security invoker set search_path = public
as $$
  with sales as (
    select si.branch_id, coalesce(sum(sii.line_total),0)::numeric(14,2) external_sales
    from sales_invoices si join sales_invoice_items sii on sii.sales_invoice_id=si.id
    where si.status='posted' and (p_start_date is null or si.invoice_date>=p_start_date)
      and (p_end_date is null or si.invoice_date<=p_end_date) group by si.branch_id
  ),
  cogs as (
    select si.branch_id, coalesce(sum(jl.debit-jl.credit),0)::numeric(14,2) sales_cogs
    from sales_invoices si join journal_entries je on je.id=si.journal_entry_id and je.status='posted'
    join journal_entry_lines jl on jl.journal_entry_id=je.id
    join accounts a on a.id=jl.account_id and a.account_code='5101'
    where si.status='posted' and (p_start_date is null or si.invoice_date>=p_start_date)
      and (p_end_date is null or si.invoice_date<=p_end_date) group by si.branch_id
  ),
  expenses as (
    select e.branch_id, coalesce(sum(e.amount),0)::numeric(14,2) operating_expenses
    from public.expenses e where e.journal_entry_id is not null
      and (p_start_date is null or e.expense_date>=p_start_date)
      and (p_end_date is null or e.expense_date<=p_end_date) group by e.branch_id
  ),
  payroll as (
    select emp.branch_id, coalesce(sum(pd.gross_amount),0)::numeric(14,2) payroll_expenses
    from payroll_details pd join payroll_periods pp on pp.id=pd.payroll_period_id and pp.journal_entry_id is not null
    join employees emp on emp.id=pd.employee_id
    where (p_start_date is null or pp.end_date>=p_start_date)
      and (p_end_date is null or pp.start_date<=p_end_date) group by emp.branch_id
  ),
  internal_in as (
    select st.branch_id, coalesce(sum(sti.quantity*coalesce(sti.internal_unit_price,0)),0)::numeric(14,2) internal_transfer_in_value
    from stock_transfers st join stock_transfer_items sti on sti.stock_transfer_id=st.id
    where st.status='posted' and st.transfer_mode='internal_sale'
      and (p_start_date is null or st.transfer_date>=p_start_date)
      and (p_end_date is null or st.transfer_date<=p_end_date) group by st.branch_id
  ),
  internal_out as (
    select src.branch_id,
      coalesce(sum(sti.quantity*coalesce(sti.internal_unit_price,0)),0)::numeric(14,2) internal_transfer_out_value,
      coalesce(sum(sti.quantity*coalesce(sti.unit_cost,0)),0)::numeric(14,2) internal_transfer_out_cost
    from stock_transfers st join stock_transfer_items sti on sti.stock_transfer_id=st.id
    join warehouses src on src.id=st.source_warehouse_id
    where st.status='posted' and st.transfer_mode='internal_sale'
      and (p_start_date is null or st.transfer_date>=p_start_date)
      and (p_end_date is null or st.transfer_date<=p_end_date) group by src.branch_id
  ),
  transport as (
    select tc.branch_id, coalesce(sum(tc.amount),0)::numeric(14,2) total_transport,
      coalesce(sum(tc.amount) filter(where tc.expense_id is null),0)::numeric(14,2) unlinked_transport
    from transportation_costs tc where tc.status='posted' and tc.cost_treatment='operating_expense'
      and (p_start_date is null or tc.transport_date>=p_start_date)
      and (p_end_date is null or tc.transport_date<=p_end_date) group by tc.branch_id
  )
  select b.id,b.branch_code,b.branch_name_ar,b.branch_type,
    coalesce(s.external_sales,0)::numeric(14,2),coalesce(c.sales_cogs,0)::numeric(14,2),
    coalesce(e.operating_expenses,0)::numeric(14,2),coalesce(t.total_transport,0)::numeric(14,2),
    coalesce(ii.internal_transfer_in_value,0)::numeric(14,2),coalesce(io.internal_transfer_out_value,0)::numeric(14,2),
    coalesce(io.internal_transfer_out_cost,0)::numeric(14,2),
    (coalesce(s.external_sales,0)-coalesce(c.sales_cogs,0)-coalesce(e.operating_expenses,0)-coalesce(t.unlinked_transport,0)-coalesce(p.payroll_expenses,0))::numeric(14,2),
    coalesce(p.payroll_expenses,0)::numeric(14,2),coalesce(t.unlinked_transport,0)::numeric(14,2)
  from company_branches b left join sales s on s.branch_id=b.id left join cogs c on c.branch_id=b.id
  left join expenses e on e.branch_id=b.id left join payroll p on p.branch_id=b.id
  left join transport t on t.branch_id=b.id left join internal_in ii on ii.branch_id=b.id
  left join internal_out io on io.branch_id=b.id where b.is_active=true
  order by b.branch_type,b.branch_name_ar;
$$;

create or replace function public.get_management_consolidated_summary(p_start_date date,p_end_date date)
returns table (
  external_sales numeric, sales_cogs numeric, operating_expenses numeric, transport_expenses numeric,
  internal_margin_to_eliminate numeric, consolidated_external_operating_result numeric,
  payroll_expenses numeric, unlinked_transport_expenses numeric
)
language sql stable security invoker set search_path = public
as $$
  with sales as (
    select coalesce(sum(sii.line_total),0)::numeric(14,2) amount from sales_invoices si
    join sales_invoice_items sii on sii.sales_invoice_id=si.id where si.status='posted'
      and (p_start_date is null or si.invoice_date>=p_start_date)
      and (p_end_date is null or si.invoice_date<=p_end_date)
  ),
  cogs as (
    select coalesce(sum(jl.debit-jl.credit),0)::numeric(14,2) amount from sales_invoices si
    join journal_entries je on je.id=si.journal_entry_id and je.status='posted'
    join journal_entry_lines jl on jl.journal_entry_id=je.id join accounts a on a.id=jl.account_id and a.account_code='5101'
    where si.status='posted' and (p_start_date is null or si.invoice_date>=p_start_date)
      and (p_end_date is null or si.invoice_date<=p_end_date)
  ),
  expenses as (
    select coalesce(sum(e.amount),0)::numeric(14,2) amount from expenses e where e.journal_entry_id is not null
      and (p_start_date is null or e.expense_date>=p_start_date)
      and (p_end_date is null or e.expense_date<=p_end_date)
  ),
  transport as (
    select coalesce(sum(tc.amount),0)::numeric(14,2) total_amount,
      coalesce(sum(tc.amount) filter(where tc.expense_id is null),0)::numeric(14,2) unlinked_amount
    from transportation_costs tc where tc.status='posted' and tc.cost_treatment='operating_expense'
      and (p_start_date is null or tc.transport_date>=p_start_date)
      and (p_end_date is null or tc.transport_date<=p_end_date)
  ),
  internal_margin as (
    select coalesce(sum(sti.quantity*(coalesce(sti.internal_unit_price,0)-coalesce(sti.unit_cost,0))),0)::numeric(14,2) amount
    from stock_transfers st join stock_transfer_items sti on sti.stock_transfer_id=st.id
    where st.status='posted' and st.transfer_mode='internal_sale'
      and (p_start_date is null or st.transfer_date>=p_start_date)
      and (p_end_date is null or st.transfer_date<=p_end_date)
  ),
  payroll as (
    select coalesce(sum(pd.gross_amount),0)::numeric(14,2) amount from payroll_details pd
    join payroll_periods pp on pp.id=pd.payroll_period_id where pp.journal_entry_id is not null
      and (p_start_date is null or pp.end_date>=p_start_date)
      and (p_end_date is null or pp.start_date<=p_end_date)
  )
  select sales.amount,cogs.amount,expenses.amount,transport.total_amount,internal_margin.amount,
    (sales.amount-cogs.amount-expenses.amount-transport.unlinked_amount-payroll.amount)::numeric(14,2),
    payroll.amount,transport.unlinked_amount from sales,cogs,expenses,transport,internal_margin,payroll;
$$;

revoke all on function public.get_branch_operating_summary(date,date) from public,anon;
revoke all on function public.get_management_consolidated_summary(date,date) from public,anon;
grant execute on function public.get_branch_operating_summary(date,date) to authenticated;
grant execute on function public.get_management_consolidated_summary(date,date) to authenticated;
