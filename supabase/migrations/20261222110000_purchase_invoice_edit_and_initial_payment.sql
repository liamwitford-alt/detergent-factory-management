ALTER TABLE public.purchase_invoices
  ADD COLUMN IF NOT EXISTS initial_payment_amount numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS initial_payment_method text,
  ADD COLUMN IF NOT EXISTS initial_payment_account_id uuid REFERENCES public.cash_bank_accounts(id),
  ADD COLUMN IF NOT EXISTS initial_payment_date date;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_invoices'::regclass AND conname='purchase_invoices_initial_payment_consistency') THEN
    ALTER TABLE public.purchase_invoices ADD CONSTRAINT purchase_invoices_initial_payment_consistency
    CHECK (initial_payment_amount >= 0 AND (
      (initial_payment_amount=0 AND initial_payment_method IS NULL AND initial_payment_account_id IS NULL)
      OR (initial_payment_amount>0 AND initial_payment_method IS NOT NULL AND initial_payment_method IN ('cash','bank_transfer','wallet','cheque','other') AND initial_payment_account_id IS NOT NULL)
    ));
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.create_purchase_invoice_with_payment(
 p_supplier_id uuid,p_warehouse_id uuid,p_invoice_date date,p_due_date date,p_notes text,p_items jsonb,p_initial_payment jsonb
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
 v_id uuid; v_item jsonb; v_product public.products%rowtype; v_qty numeric; v_price numeric; v_discount numeric; v_unit_id uuid;
 v_user uuid:=auth.uid(); v_branch_id uuid;
 v_amount numeric(14,2):=coalesce(nullif(p_initial_payment->>'amount','')::numeric,0);
 v_method text:=nullif(p_initial_payment->>'method','');
 v_account uuid:=nullif(p_initial_payment->>'account_id','')::uuid;
 v_date date:=coalesce(nullif(p_initial_payment->>'date','')::date,current_date);
 v_total numeric(14,2):=0;
BEGIN
 IF v_user IS NULL OR NOT public.has_factory_access() THEN RAISE EXCEPTION 'غير مصرح لك بإنشاء مسودة فاتورة مشتريات'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.suppliers WHERE id=p_supplier_id AND is_active) THEN RAISE EXCEPTION 'اختر مورداً نشطاً'; END IF;
 SELECT branch_id INTO v_branch_id FROM public.warehouses WHERE id=p_warehouse_id AND is_active;
 IF NOT FOUND THEN RAISE EXCEPTION 'اختر مخزناً نشطاً'; END IF;
 IF p_items IS NULL OR jsonb_typeof(p_items)<>'array' OR jsonb_array_length(p_items)=0 THEN RAISE EXCEPTION 'أضف صنفاً واحداً على الأقل'; END IF;
 IF v_amount<0 THEN RAISE EXCEPTION 'مبلغ السداد لا يمكن أن يكون سالباً'; END IF;
 IF v_amount>0 THEN
  IF v_method NOT IN ('cash','bank_transfer','wallet','cheque','other') OR v_account IS NULL THEN RAISE EXCEPTION 'حدد طريقة الدفع والحساب المالي للسداد الأولي'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.cash_bank_accounts WHERE id=v_account AND is_active) THEN RAISE EXCEPTION 'الحساب المالي المختار غير موجود أو غير نشط'; END IF;
 ELSE v_method:=NULL; v_account:=NULL;
 END IF;
 INSERT INTO public.purchase_invoices(supplier_id,warehouse_id,branch_id,invoice_date,due_date,status,notes,created_by,initial_payment_amount,initial_payment_method,initial_payment_account_id,initial_payment_date)
 VALUES(p_supplier_id,p_warehouse_id,v_branch_id,coalesce(p_invoice_date,current_date),p_due_date,'draft',p_notes,v_user,v_amount,v_method,v_account,CASE WHEN v_amount>0 THEN v_date ELSE NULL END)
 RETURNING id INTO v_id;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
  SELECT * INTO v_product FROM public.products WHERE id=(v_item->>'product_id')::uuid;
  IF NOT FOUND OR NOT v_product.is_active OR NOT v_product.is_purchasable THEN RAISE EXCEPTION 'يوجد صنف غير نشط أو غير مسموح بشرائه'; END IF;
  v_unit_id:=(v_item->>'unit_id')::uuid;
  IF v_product.base_unit_id IS NULL OR v_unit_id IS DISTINCT FROM v_product.base_unit_id THEN RAISE EXCEPTION 'وحدة الصنف يجب أن تكون وحدته الأساسية'; END IF;
  v_qty:=(v_item->>'quantity')::numeric; v_price:=(v_item->>'unit_price')::numeric; v_discount:=coalesce((v_item->>'discount_amount')::numeric,0);
  IF v_qty IS NULL OR v_qty<=0 OR v_price IS NULL OR v_price<0 OR v_discount<0 OR v_discount>v_qty*v_price THEN RAISE EXCEPTION 'راجع الكمية والسعر والخصم في أصناف الفاتورة'; END IF;
  INSERT INTO public.purchase_invoice_items(purchase_invoice_id,product_id,unit_id,quantity,unit_price,discount_amount,tax_rate,tax_amount,line_total)
  VALUES(v_id,v_product.id,v_unit_id,v_qty,v_price,v_discount,0,0,round(v_qty*v_price-v_discount,2));
  v_total:=v_total+round(v_qty*v_price-v_discount,2);
 END LOOP;
 IF v_total<=0 THEN RAISE EXCEPTION 'الفاتورة لا تحتوي على أصناف بقيمة صحيحة'; END IF;
 IF v_amount>v_total THEN RAISE EXCEPTION 'مبلغ السداد الأولي أكبر من إجمالي الفاتورة'; END IF;
 RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_purchase_invoice(
 p_purchase_invoice_id uuid,p_supplier_id uuid,p_warehouse_id uuid,p_invoice_date date,p_due_date date,p_notes text,p_items jsonb,p_initial_payment jsonb
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
 v_invoice public.purchase_invoices%rowtype; v_item jsonb; v_product public.products%rowtype; v_qty numeric; v_price numeric; v_discount numeric; v_unit_id uuid;
 v_branch_id uuid; v_user uuid:=auth.uid();
 v_amount numeric(14,2):=coalesce(nullif(p_initial_payment->>'amount','')::numeric,0);
 v_method text:=nullif(p_initial_payment->>'method','');
 v_account uuid:=nullif(p_initial_payment->>'account_id','')::uuid;
 v_date date:=coalesce(nullif(p_initial_payment->>'date','')::date,current_date);
 v_total numeric(14,2):=0;
BEGIN
 IF v_user IS NULL OR NOT public.has_factory_access() THEN RAISE EXCEPTION 'غير مصرح لك بتعديل فاتورة المشتريات'; END IF;
 SELECT * INTO v_invoice FROM public.purchase_invoices WHERE id=p_purchase_invoice_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'فاتورة المشتريات غير موجودة'; END IF;
 IF v_invoice.status<>'draft' OR v_invoice.journal_entry_id IS NOT NULL THEN RAISE EXCEPTION 'لا يمكن تعديل فاتورة تم ترحيلها'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.suppliers WHERE id=p_supplier_id AND is_active) THEN RAISE EXCEPTION 'اختر مورداً نشطاً'; END IF;
 SELECT branch_id INTO v_branch_id FROM public.warehouses WHERE id=p_warehouse_id AND is_active;
 IF NOT FOUND THEN RAISE EXCEPTION 'اختر مخزناً نشطاً'; END IF;
 IF p_items IS NULL OR jsonb_typeof(p_items)<>'array' OR jsonb_array_length(p_items)=0 THEN RAISE EXCEPTION 'أضف صنفاً واحداً على الأقل'; END IF;
 IF v_amount<0 THEN RAISE EXCEPTION 'مبلغ السداد لا يمكن أن يكون سالباً'; END IF;
 IF v_amount>0 THEN
  IF v_method NOT IN ('cash','bank_transfer','wallet','cheque','other') OR v_account IS NULL THEN RAISE EXCEPTION 'حدد طريقة الدفع والحساب المالي للسداد الأولي'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.cash_bank_accounts WHERE id=v_account AND is_active) THEN RAISE EXCEPTION 'الحساب المالي المختار غير موجود أو غير نشط'; END IF;
 ELSE v_method:=NULL; v_account:=NULL;
 END IF;
 DELETE FROM public.purchase_invoice_items WHERE purchase_invoice_id=p_purchase_invoice_id;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
  SELECT * INTO v_product FROM public.products WHERE id=(v_item->>'product_id')::uuid;
  IF NOT FOUND OR NOT v_product.is_active OR NOT v_product.is_purchasable THEN RAISE EXCEPTION 'يوجد صنف غير نشط أو غير مسموح بشرائه'; END IF;
  v_unit_id:=(v_item->>'unit_id')::uuid;
  IF v_product.base_unit_id IS NULL OR v_unit_id IS DISTINCT FROM v_product.base_unit_id THEN RAISE EXCEPTION 'وحدة الصنف يجب أن تكون وحدته الأساسية'; END IF;
  v_qty:=(v_item->>'quantity')::numeric; v_price:=(v_item->>'unit_price')::numeric; v_discount:=coalesce((v_item->>'discount_amount')::numeric,0);
  IF v_qty IS NULL OR v_qty<=0 OR v_price IS NULL OR v_price<0 OR v_discount<0 OR v_discount>v_qty*v_price THEN RAISE EXCEPTION 'راجع الكمية والسعر والخصم في أصناف الفاتورة'; END IF;
  INSERT INTO public.purchase_invoice_items(purchase_invoice_id,product_id,unit_id,quantity,unit_price,discount_amount,tax_rate,tax_amount,line_total)
  VALUES(p_purchase_invoice_id,v_product.id,v_unit_id,v_qty,v_price,v_discount,0,0,round(v_qty*v_price-v_discount,2));
  v_total:=v_total+round(v_qty*v_price-v_discount,2);
 END LOOP;
 IF v_total<=0 THEN RAISE EXCEPTION 'الفاتورة لا تحتوي على أصناف بقيمة صحيحة'; END IF;
 IF v_amount>v_total THEN RAISE EXCEPTION 'مبلغ السداد الأولي أكبر من إجمالي الفاتورة'; END IF;
 UPDATE public.purchase_invoices SET supplier_id=p_supplier_id,warehouse_id=p_warehouse_id,branch_id=v_branch_id,
  invoice_date=coalesce(p_invoice_date,current_date),due_date=p_due_date,notes=p_notes,
  initial_payment_amount=v_amount,initial_payment_method=v_method,initial_payment_account_id=v_account,
  initial_payment_date=CASE WHEN v_amount>0 THEN v_date ELSE NULL END,updated_at=now()
 WHERE id=p_purchase_invoice_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.apply_initial_purchase_payment()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
BEGIN
 IF OLD.status='draft' AND NEW.status='posted' AND NEW.initial_payment_amount>0 THEN
  PERFORM public.record_purchase_payment(NEW.id,NEW.initial_payment_amount,NEW.initial_payment_method,
   NEW.initial_payment_account_id,coalesce(NEW.initial_payment_date,current_date),
   'السداد الأولي المسجل عند إنشاء فاتورة المشتريات',NULL);
 END IF;
 RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_apply_initial_purchase_payment ON public.purchase_invoices;
CREATE TRIGGER trg_apply_initial_purchase_payment
AFTER UPDATE OF status ON public.purchase_invoices
FOR EACH ROW WHEN (OLD.status='draft' AND NEW.status='posted' AND NEW.initial_payment_amount>0)
EXECUTE FUNCTION public.apply_initial_purchase_payment();

REVOKE ALL ON FUNCTION public.create_purchase_invoice_with_payment(uuid,uuid,date,date,text,jsonb,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_purchase_invoice(uuid,uuid,uuid,date,date,text,jsonb,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.apply_initial_purchase_payment() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_purchase_invoice_with_payment(uuid,uuid,date,date,text,jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_purchase_invoice(uuid,uuid,uuid,date,date,text,jsonb,jsonb) TO authenticated;
