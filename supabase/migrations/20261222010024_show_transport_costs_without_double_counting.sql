-- Show linked transportation records as a separate informational total while
-- counting their accounting expense only once in operating_expenses.
CREATE OR REPLACE VIEW public.branch_operating_summary_v WITH (security_invoker=true) AS
WITH sales AS (
 SELECT si.branch_id,COALESCE(SUM(sii.line_total),0)::numeric(14,2) external_sales FROM public.sales_invoices si
 JOIN public.sales_invoice_items sii ON sii.sales_invoice_id=si.id WHERE si.status='posted' GROUP BY si.branch_id
), cogs AS (
 SELECT si.branch_id,COALESCE(SUM(jl.debit-jl.credit),0)::numeric(14,2) sales_cogs FROM public.sales_invoices si
 JOIN public.journal_entries je ON je.id=si.journal_entry_id AND je.status='posted'
 JOIN public.journal_entry_lines jl ON jl.journal_entry_id=je.id JOIN public.accounts a ON a.id=jl.account_id AND a.account_code='5101'
 WHERE si.status='posted' GROUP BY si.branch_id
), expenses AS (
 SELECT e.branch_id,COALESCE(SUM(e.amount),0)::numeric(14,2) operating_expenses FROM public.expenses e WHERE e.journal_entry_id IS NOT NULL GROUP BY e.branch_id
), payroll AS (
 SELECT emp.branch_id,COALESCE(SUM(pd.gross_amount),0)::numeric(14,2) payroll_expenses FROM public.payroll_details pd
 JOIN public.payroll_periods pp ON pp.id=pd.payroll_period_id AND pp.journal_entry_id IS NOT NULL JOIN public.employees emp ON emp.id=pd.employee_id GROUP BY emp.branch_id
), internal_in AS (
 SELECT st.branch_id,COALESCE(SUM(sti.quantity*COALESCE(sti.internal_unit_price,0)),0)::numeric(14,2) internal_transfer_in_value
 FROM public.stock_transfers st JOIN public.stock_transfer_items sti ON sti.stock_transfer_id=st.id WHERE st.status='posted' AND st.transfer_mode='internal_sale' GROUP BY st.branch_id
), internal_out AS (
 SELECT src.branch_id,COALESCE(SUM(sti.quantity*COALESCE(sti.internal_unit_price,0)),0)::numeric(14,2) internal_transfer_out_value,
 COALESCE(SUM(sti.quantity*COALESCE(sti.unit_cost,0)),0)::numeric(14,2) internal_transfer_out_cost
 FROM public.stock_transfers st JOIN public.stock_transfer_items sti ON sti.stock_transfer_id=st.id JOIN public.warehouses src ON src.id=st.source_warehouse_id
 WHERE st.status='posted' AND st.transfer_mode='internal_sale' GROUP BY src.branch_id
), transport AS (
 SELECT tc.branch_id,COALESCE(SUM(tc.amount),0)::numeric(14,2) total_transport,
 COALESCE(SUM(tc.amount) FILTER(WHERE tc.expense_id IS NULL),0)::numeric(14,2) unlinked_transport
 FROM public.transportation_costs tc WHERE tc.status='posted' AND tc.cost_treatment='operating_expense' GROUP BY tc.branch_id
)
SELECT b.id branch_id,b.branch_code,b.branch_name_ar,b.branch_type,
 COALESCE(s.external_sales,0)::numeric(14,2) external_sales,COALESCE(c.sales_cogs,0)::numeric(14,2) sales_cogs,
 COALESCE(e.operating_expenses,0)::numeric(14,2) operating_expenses,COALESCE(t.total_transport,0)::numeric(14,2) transport_expenses,
 COALESCE(ii.internal_transfer_in_value,0)::numeric(14,2) internal_transfer_in_value,
 COALESCE(io.internal_transfer_out_value,0)::numeric(14,2) internal_transfer_out_value,
 COALESCE(io.internal_transfer_out_cost,0)::numeric(14,2) internal_transfer_out_cost,
 (COALESCE(s.external_sales,0)-COALESCE(c.sales_cogs,0)-COALESCE(e.operating_expenses,0)-COALESCE(t.unlinked_transport,0)-COALESCE(p.payroll_expenses,0))::numeric(14,2) external_operating_result,
 COALESCE(p.payroll_expenses,0)::numeric(14,2) payroll_expenses,
 COALESCE(t.unlinked_transport,0)::numeric(14,2) unlinked_transport_expenses
FROM public.company_branches b LEFT JOIN sales s ON s.branch_id=b.id LEFT JOIN cogs c ON c.branch_id=b.id
LEFT JOIN expenses e ON e.branch_id=b.id LEFT JOIN payroll p ON p.branch_id=b.id LEFT JOIN transport t ON t.branch_id=b.id
LEFT JOIN internal_in ii ON ii.branch_id=b.id LEFT JOIN internal_out io ON io.branch_id=b.id WHERE b.is_active=true;

CREATE OR REPLACE VIEW public.management_consolidated_summary_v WITH (security_invoker=true) AS
SELECT
 COALESCE((SELECT SUM(sii.line_total) FROM public.sales_invoices si JOIN public.sales_invoice_items sii ON sii.sales_invoice_id=si.id WHERE si.status='posted'),0)::numeric(14,2) external_sales,
 COALESCE((SELECT SUM(jl.debit-jl.credit) FROM public.sales_invoices si JOIN public.journal_entries je ON je.id=si.journal_entry_id AND je.status='posted'
 JOIN public.journal_entry_lines jl ON jl.journal_entry_id=je.id JOIN public.accounts a ON a.id=jl.account_id AND a.account_code='5101' WHERE si.status='posted'),0)::numeric(14,2) sales_cogs,
 COALESCE((SELECT SUM(e.amount) FROM public.expenses e WHERE e.journal_entry_id IS NOT NULL),0)::numeric(14,2) operating_expenses,
 COALESCE((SELECT SUM(tc.amount) FROM public.transportation_costs tc WHERE tc.status='posted' AND tc.cost_treatment='operating_expense'),0)::numeric(14,2) transport_expenses,
 COALESCE((SELECT SUM(sti.quantity*(COALESCE(sti.internal_unit_price,0)-COALESCE(sti.unit_cost,0))) FROM public.stock_transfers st JOIN public.stock_transfer_items sti ON sti.stock_transfer_id=st.id WHERE st.status='posted' AND st.transfer_mode='internal_sale'),0)::numeric(14,2) internal_margin_to_eliminate,
 (COALESCE((SELECT SUM(sii.line_total) FROM public.sales_invoices si JOIN public.sales_invoice_items sii ON sii.sales_invoice_id=si.id WHERE si.status='posted'),0)
 -COALESCE((SELECT SUM(jl.debit-jl.credit) FROM public.sales_invoices si JOIN public.journal_entries je ON je.id=si.journal_entry_id AND je.status='posted'
 JOIN public.journal_entry_lines jl ON jl.journal_entry_id=je.id JOIN public.accounts a ON a.id=jl.account_id AND a.account_code='5101' WHERE si.status='posted'),0)
 -COALESCE((SELECT SUM(e.amount) FROM public.expenses e WHERE e.journal_entry_id IS NOT NULL),0)
 -COALESCE((SELECT SUM(tc.amount) FROM public.transportation_costs tc WHERE tc.status='posted' AND tc.cost_treatment='operating_expense' AND tc.expense_id IS NULL),0)
 -COALESCE((SELECT SUM(pd.gross_amount) FROM public.payroll_details pd JOIN public.payroll_periods pp ON pp.id=pd.payroll_period_id WHERE pp.journal_entry_id IS NOT NULL),0)
 )::numeric(14,2) consolidated_external_operating_result,
 COALESCE((SELECT SUM(pd.gross_amount) FROM public.payroll_details pd JOIN public.payroll_periods pp ON pp.id=pd.payroll_period_id WHERE pp.journal_entry_id IS NOT NULL),0)::numeric(14,2) payroll_expenses,
 COALESCE((SELECT SUM(tc.amount) FROM public.transportation_costs tc WHERE tc.status='posted' AND tc.cost_treatment='operating_expense' AND tc.expense_id IS NULL),0)::numeric(14,2) unlinked_transport_expenses;