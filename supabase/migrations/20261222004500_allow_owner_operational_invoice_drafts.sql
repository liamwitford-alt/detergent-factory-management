-- Allow owner to prepare sales and purchase invoice drafts.
-- Posting remains restricted to factory administrators.
CREATE OR REPLACE FUNCTION public.create_sales_invoice(
  p_customer_id uuid,p_warehouse_id uuid,p_invoice_date date,p_due_date date,p_notes text,p_items jsonb
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid:=auth.uid(); v_invoice_id uuid; v_item jsonb;
  v_product public.products%rowtype; v_unit_id uuid; v_qty numeric;
  v_price numeric; v_discount numeric; v_branch_id uuid;
BEGIN
  IF v_user_id IS NULL OR NOT public.has_factory_access() THEN
    RAISE EXCEPTION 'غير مصرح لك بإنشاء مسودة فاتورة مبيعات';
  END IF;
  SELECT branch_id INTO v_branch_id FROM public.warehouses WHERE id=p_warehouse_id AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'المخزن غير موجود أو غير نشط'; END IF;
  IF p_customer_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.customers WHERE id=p_customer_id AND is_active) THEN
    RAISE EXCEPTION 'العميل غير موجود أو غير نشط';
  END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items)<>'array' OR jsonb_array_length(p_items)=0 THEN
    RAISE EXCEPTION 'أضف صنفاً واحداً على الأقل للفاتورة';
  END IF;
  INSERT INTO public.sales_invoices(customer_id,warehouse_id,branch_id,invoice_date,due_date,notes,created_by,status)
  VALUES(p_customer_id,p_warehouse_id,v_branch_id,COALESCE(p_invoice_date,current_date),p_due_date,p_notes,v_user_id,'draft')
  RETURNING id INTO v_invoice_id;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product FROM public.products
    WHERE id=(v_item->>'product_id')::uuid AND is_active AND is_sellable;
    IF NOT FOUND THEN RAISE EXCEPTION 'أحد الأصناف غير موجود أو غير مفعّل للبيع'; END IF;
    v_unit_id:=(v_item->>'unit_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
    v_price:=(v_item->>'unit_price')::numeric; v_discount:=COALESCE((v_item->>'discount_amount')::numeric,0);
    IF v_product.base_unit_id IS NULL OR v_unit_id<>v_product.base_unit_id THEN
      RAISE EXCEPTION 'وحدة الصنف يجب أن تكون الوحدة الأساسية المسجلة له';
    END IF;
    IF v_qty IS NULL OR v_qty<=0 OR v_price IS NULL OR v_price<0 OR v_discount<0 OR v_discount>v_qty*v_price THEN
      RAISE EXCEPTION 'راجع الكمية والسعر والخصم لأحد الأصناف';
    END IF;
    INSERT INTO public.sales_invoice_items(sales_invoice_id,product_id,unit_id,quantity,unit_price,discount_amount,tax_rate,tax_amount,line_total,notes)
    VALUES(v_invoice_id,v_product.id,v_unit_id,v_qty,v_price,v_discount,0,0,round(v_qty*v_price-v_discount,2),nullif(v_item->>'notes',''));
  END LOOP;
  RETURN v_invoice_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_purchase_invoice(
  p_supplier_id uuid,p_warehouse_id uuid,p_invoice_date date,p_due_date date,p_notes text,p_items jsonb
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
  v_id uuid; v_item jsonb; v_product public.products%rowtype; v_qty numeric;
  v_price numeric; v_discount numeric; v_unit_id uuid; v_count integer:=0;
  v_user uuid:=auth.uid(); v_branch_id uuid;
BEGIN
  IF v_user IS NULL OR NOT public.has_factory_access() THEN
    RAISE EXCEPTION 'غير مصرح لك بإنشاء مسودة فاتورة مشتريات';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.suppliers WHERE id=p_supplier_id AND is_active) THEN
    RAISE EXCEPTION 'اختر مورداً نشطاً';
  END IF;
  SELECT branch_id INTO v_branch_id FROM public.warehouses WHERE id=p_warehouse_id AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'اختر مخزناً نشطاً'; END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items)<>'array' OR jsonb_array_length(p_items)=0 THEN
    RAISE EXCEPTION 'أضف صنفاً واحداً على الأقل';
  END IF;
  INSERT INTO public.purchase_invoices(supplier_id,warehouse_id,branch_id,invoice_date,due_date,status,notes,created_by)
  VALUES(p_supplier_id,p_warehouse_id,v_branch_id,COALESCE(p_invoice_date,current_date),p_due_date,'draft',p_notes,v_user)
  RETURNING id INTO v_id;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product FROM public.products WHERE id=(v_item->>'product_id')::uuid;
    IF NOT FOUND OR NOT v_product.is_active OR NOT v_product.is_purchasable THEN
      RAISE EXCEPTION 'يوجد صنف غير نشط أو غير مسموح بشرائه';
    END IF;
    v_unit_id:=(v_item->>'unit_id')::uuid;
    IF v_product.base_unit_id IS NULL OR v_unit_id IS DISTINCT FROM v_product.base_unit_id THEN
      RAISE EXCEPTION 'وحدة الصنف يجب أن تكون وحدته الأساسية';
    END IF;
    v_qty:=(v_item->>'quantity')::numeric; v_price:=(v_item->>'unit_price')::numeric;
    v_discount:=COALESCE((v_item->>'discount_amount')::numeric,0);
    IF v_qty<=0 OR v_price<0 OR v_discount<0 OR v_discount>v_qty*v_price THEN
      RAISE EXCEPTION 'راجع الكمية والسعر والخصم في أصناف الفاتورة';
    END IF;
    INSERT INTO public.purchase_invoice_items(purchase_invoice_id,product_id,unit_id,quantity,unit_price,discount_amount,tax_rate,tax_amount,line_total)
    VALUES(v_id,v_product.id,v_unit_id,v_qty,v_price,v_discount,0,0,(v_qty*v_price)-v_discount);
    v_count:=v_count+1;
  END LOOP;
  IF v_count=0 THEN RAISE EXCEPTION 'الفاتورة لا تحتوي على أصناف'; END IF;
  RETURN v_id;
END;
$function$;
GRANT EXECUTE ON FUNCTION public.create_sales_invoice(uuid,uuid,date,date,text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_purchase_invoice(uuid,uuid,date,date,text,jsonb) TO authenticated;