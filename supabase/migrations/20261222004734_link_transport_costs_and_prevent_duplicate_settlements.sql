CREATE OR REPLACE FUNCTION public.link_transportation_cost_expense(p_transportation_cost_id uuid,p_expense_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_user uuid:=auth.uid(); v_transport public.transportation_costs%rowtype; v_expense public.expenses%rowtype;
BEGIN
 IF v_user IS NULL OR NOT public.has_factory_admin_access() THEN RAISE EXCEPTION 'ربط تكلفة النقل بمصروف مرحّل متاح لمسؤول النظام فقط'; END IF;
 SELECT * INTO v_transport FROM public.transportation_costs WHERE id=p_transportation_cost_id FOR UPDATE;
 IF NOT FOUND OR v_transport.status<>'draft' THEN RAISE EXCEPTION 'سجل النقل غير موجود أو ليس مسودة'; END IF;
 IF v_transport.cost_treatment<>'operating_expense' THEN RAISE EXCEPTION 'تكلفة اقتناء المخزون لا تربط بمصروف تشغيلي؛ يجب توزيعها على تكلفة الأصناف'; END IF;
 SELECT * INTO v_expense FROM public.expenses WHERE id=p_expense_id FOR UPDATE;
 IF NOT FOUND OR v_expense.journal_entry_id IS NULL THEN RAISE EXCEPTION 'يجب اختيار مصروف تم ترحيله محاسبياً'; END IF;
 IF abs(v_expense.amount-v_transport.amount)>0.01 THEN RAISE EXCEPTION 'قيمة المصروف لا تطابق أجرة النقل'; END IF;
 IF v_transport.branch_id IS NOT NULL AND v_expense.branch_id IS DISTINCT FROM v_transport.branch_id THEN RAISE EXCEPTION 'مركز النشاط في المصروف لا يطابق سجل النقل'; END IF;
 IF v_expense.id IN (SELECT expense_id FROM public.transportation_costs WHERE expense_id IS NOT NULL) THEN RAISE EXCEPTION 'هذا المصروف مرتبط بسجل نقل آخر بالفعل'; END IF;
 UPDATE public.transportation_costs SET expense_id=p_expense_id,status='posted',updated_at=now() WHERE id=p_transportation_cost_id;
 RETURN p_transportation_cost_id;
END;
$function$;
GRANT EXECUTE ON FUNCTION public.link_transportation_cost_expense(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_branch_transfer_settlement(
 p_stock_transfer_item_id uuid,p_settlement_type text,p_quantity numeric,
 p_settlement_date date DEFAULT current_date,p_sales_invoice_id uuid DEFAULT NULL,p_notes text DEFAULT NULL
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
 v_user uuid:=auth.uid(); v_item public.stock_transfer_items%rowtype; v_transfer public.stock_transfers%rowtype;
 v_sold numeric; v_returned numeric; v_invoice_qty numeric; v_prior_invoice_qty numeric; v_settlement_id uuid; v_cost numeric;
BEGIN
 IF v_user IS NULL OR NOT public.has_factory_access() THEN RAISE EXCEPTION 'غير مصرح لك بتسوية عهدة الفرع'; END IF;
 IF p_quantity IS NULL OR p_quantity<=0 THEN RAISE EXCEPTION 'أدخل كمية تسوية أكبر من صفر'; END IF;
 IF p_settlement_type NOT IN ('sold','returned') THEN RAISE EXCEPTION 'نوع التسوية غير صحيح'; END IF;
 SELECT * INTO v_item FROM public.stock_transfer_items WHERE id=p_stock_transfer_item_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'بند التحويل غير موجود'; END IF;
 SELECT * INTO v_transfer FROM public.stock_transfers WHERE id=v_item.stock_transfer_id FOR UPDATE;
 IF v_transfer.status<>'posted' OR v_transfer.transfer_mode<>'consignment' THEN RAISE EXCEPTION 'التسوية متاحة للتحويلات المرحلة بنظام الأمانة فقط'; END IF;
 SELECT COALESCE(SUM(quantity) FILTER(WHERE settlement_type='sold'),0),COALESCE(SUM(quantity) FILTER(WHERE settlement_type='returned'),0)
 INTO v_sold,v_returned FROM public.branch_transfer_settlements WHERE stock_transfer_item_id=p_stock_transfer_item_id;
 IF v_sold+v_returned+p_quantity>v_item.quantity THEN RAISE EXCEPTION 'الكمية المسواة تتجاوز الكمية المحولة والمتبقية'; END IF;
 IF p_settlement_type='sold' THEN
  IF p_sales_invoice_id IS NULL THEN RAISE EXCEPTION 'اربط الكمية المباعة بفاتورة مبيعات مرحلة'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.sales_invoices si WHERE si.id=p_sales_invoice_id AND si.status='posted' AND si.warehouse_id=v_transfer.destination_warehouse_id AND si.branch_id=v_transfer.branch_id) THEN
   RAISE EXCEPTION 'فاتورة البيع يجب أن تكون مرحلة ومن مخزن الفرع المستلم';
  END IF;
  SELECT COALESCE(SUM(sii.quantity),0) INTO v_invoice_qty FROM public.sales_invoice_items sii WHERE sii.sales_invoice_id=p_sales_invoice_id AND sii.product_id=v_item.product_id;
  SELECT COALESCE(SUM(bs.quantity),0) INTO v_prior_invoice_qty FROM public.branch_transfer_settlements bs
   JOIN public.stock_transfer_items prior_item ON prior_item.id=bs.stock_transfer_item_id
   WHERE bs.sales_invoice_id=p_sales_invoice_id AND bs.settlement_type='sold' AND prior_item.product_id=v_item.product_id;
  IF v_invoice_qty<v_prior_invoice_qty+p_quantity THEN RAISE EXCEPTION 'إجمالي كميات التسوية المرتبطة بفاتورة البيع يتجاوز كمية الصنف في الفاتورة'; END IF;
 ELSE
  v_cost:=v_item.unit_cost;
  IF v_cost IS NULL OR v_cost<=0 THEN
   SELECT COALESCE(SUM(sm.quantity*sm.unit_cost)/NULLIF(SUM(sm.quantity),0),0) INTO v_cost
   FROM public.stock_movements sm WHERE sm.product_id=v_item.product_id AND sm.warehouse_id=v_transfer.source_warehouse_id AND sm.unit_id=v_item.unit_id
    AND sm.movement_type IN ('purchase','production_in','return_in','transfer_in','adjustment_in') AND sm.unit_cost IS NOT NULL;
  END IF;
  IF v_cost IS NULL OR v_cost<=0 THEN RAISE EXCEPTION 'تعذر تحديد تكلفة المرتجع'; END IF;
  PERFORM public.record_stock_movement(v_item.product_id,v_transfer.destination_warehouse_id,v_item.unit_id,'transfer_out',p_quantity,v_cost,COALESCE(p_settlement_date,current_date)::timestamptz,'مرتجع عهدة تحويل رقم '||v_transfer.transfer_number,p_stock_transfer_item_id);
  PERFORM public.record_stock_movement(v_item.product_id,v_transfer.source_warehouse_id,v_item.unit_id,'transfer_in',p_quantity,v_cost,COALESCE(p_settlement_date,current_date)::timestamptz,'استلام مرتجع عهدة تحويل رقم '||v_transfer.transfer_number,p_stock_transfer_item_id);
 END IF;
 INSERT INTO public.branch_transfer_settlements(stock_transfer_item_id,settlement_type,quantity,settlement_date,sales_invoice_id,notes,created_by)
 VALUES(p_stock_transfer_item_id,p_settlement_type,p_quantity,COALESCE(p_settlement_date,current_date),p_sales_invoice_id,NULLIF(BTRIM(p_notes),''),v_user)
 RETURNING id INTO v_settlement_id;
 SELECT CASE WHEN COALESCE(SUM(quantity),0)>=v_item.quantity THEN 'settled' WHEN COALESCE(SUM(quantity),0)>0 THEN 'partial' ELSE 'pending' END
 INTO v_transfer.settlement_status FROM public.branch_transfer_settlements
 WHERE stock_transfer_item_id IN (SELECT id FROM public.stock_transfer_items WHERE stock_transfer_id=v_transfer.id);
 UPDATE public.stock_transfers SET settlement_status=v_transfer.settlement_status,updated_at=now() WHERE id=v_transfer.id;
 RETURN v_settlement_id;
END;
$function$;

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
 SELECT e.branch_id,COALESCE(SUM(e.amount),0)::numeric(14,2) operating_expenses FROM public.expenses e
 WHERE e.journal_entry_id IS NOT NULL GROUP BY e.branch_id
), internal_in AS (
 SELECT st.branch_id,COALESCE(SUM(sti.quantity*COALESCE(sti.internal_unit_price,0)),0)::numeric(14,2) internal_transfer_in_value
 FROM public.stock_transfers st JOIN public.stock_transfer_items sti ON sti.stock_transfer_id=st.id
 WHERE st.status='posted' AND st.transfer_mode='internal_sale' GROUP BY st.branch_id
), internal_out AS (
 SELECT src.branch_id,COALESCE(SUM(sti.quantity*COALESCE(sti.internal_unit_price,0)),0)::numeric(14,2) internal_transfer_out_value,
 COALESCE(SUM(sti.quantity*COALESCE(sti.unit_cost,0)),0)::numeric(14,2) internal_transfer_out_cost
 FROM public.stock_transfers st JOIN public.stock_transfer_items sti ON sti.stock_transfer_id=st.id
 JOIN public.warehouses src ON src.id=st.source_warehouse_id
 WHERE st.status='posted' AND st.transfer_mode='internal_sale' GROUP BY src.branch_id
), transport AS (
 SELECT tc.branch_id,COALESCE(SUM(tc.amount),0)::numeric(14,2) transport_expenses FROM public.transportation_costs tc
 WHERE tc.status='posted' AND tc.cost_treatment='operating_expense' AND tc.expense_id IS NULL GROUP BY tc.branch_id
)
SELECT b.id branch_id,b.branch_code,b.branch_name_ar,b.branch_type,
 COALESCE(s.external_sales,0)::numeric(14,2) external_sales,COALESCE(c.sales_cogs,0)::numeric(14,2) sales_cogs,
 COALESCE(e.operating_expenses,0)::numeric(14,2) operating_expenses,COALESCE(t.transport_expenses,0)::numeric(14,2) transport_expenses,
 COALESCE(ii.internal_transfer_in_value,0)::numeric(14,2) internal_transfer_in_value,
 COALESCE(io.internal_transfer_out_value,0)::numeric(14,2) internal_transfer_out_value,
 COALESCE(io.internal_transfer_out_cost,0)::numeric(14,2) internal_transfer_out_cost,
 (COALESCE(s.external_sales,0)-COALESCE(c.sales_cogs,0)-COALESCE(e.operating_expenses,0)-COALESCE(t.transport_expenses,0))::numeric(14,2) external_operating_result
FROM public.company_branches b LEFT JOIN sales s ON s.branch_id=b.id LEFT JOIN cogs c ON c.branch_id=b.id
LEFT JOIN expenses e ON e.branch_id=b.id LEFT JOIN transport t ON t.branch_id=b.id LEFT JOIN internal_in ii ON ii.branch_id=b.id
LEFT JOIN internal_out io ON io.branch_id=b.id WHERE b.is_active=true;

CREATE OR REPLACE VIEW public.management_consolidated_summary_v WITH (security_invoker=true) AS
SELECT
 COALESCE((SELECT SUM(sii.line_total) FROM public.sales_invoices si JOIN public.sales_invoice_items sii ON sii.sales_invoice_id=si.id WHERE si.status='posted'),0)::numeric(14,2) external_sales,
 COALESCE((SELECT SUM(jl.debit-jl.credit) FROM public.sales_invoices si JOIN public.journal_entries je ON je.id=si.journal_entry_id AND je.status='posted'
  JOIN public.journal_entry_lines jl ON jl.journal_entry_id=je.id JOIN public.accounts a ON a.id=jl.account_id AND a.account_code='5101' WHERE si.status='posted'),0)::numeric(14,2) sales_cogs,
 COALESCE((SELECT SUM(e.amount) FROM public.expenses e WHERE e.journal_entry_id IS NOT NULL),0)::numeric(14,2) operating_expenses,
 COALESCE((SELECT SUM(tc.amount) FROM public.transportation_costs tc WHERE tc.status='posted' AND tc.cost_treatment='operating_expense' AND tc.expense_id IS NULL),0)::numeric(14,2) transport_expenses,
 COALESCE((SELECT SUM(sti.quantity*(COALESCE(sti.internal_unit_price,0)-COALESCE(sti.unit_cost,0))) FROM public.stock_transfers st
  JOIN public.stock_transfer_items sti ON sti.stock_transfer_id=st.id WHERE st.status='posted' AND st.transfer_mode='internal_sale'),0)::numeric(14,2) internal_margin_to_eliminate,
 (COALESCE((SELECT SUM(sii.line_total) FROM public.sales_invoices si JOIN public.sales_invoice_items sii ON sii.sales_invoice_id=si.id WHERE si.status='posted'),0)
 -COALESCE((SELECT SUM(jl.debit-jl.credit) FROM public.sales_invoices si JOIN public.journal_entries je ON je.id=si.journal_entry_id AND je.status='posted'
  JOIN public.journal_entry_lines jl ON jl.journal_entry_id=je.id JOIN public.accounts a ON a.id=jl.account_id AND a.account_code='5101' WHERE si.status='posted'),0)
 -COALESCE((SELECT SUM(e.amount) FROM public.expenses e WHERE e.journal_entry_id IS NOT NULL),0)
 -COALESCE((SELECT SUM(tc.amount) FROM public.transportation_costs tc WHERE tc.status='posted' AND tc.cost_treatment='operating_expense' AND tc.expense_id IS NULL),0)
 )::numeric(14,2) consolidated_external_operating_result;
