DROP POLICY IF EXISTS transportation_costs_insert_access ON public.transportation_costs;
CREATE POLICY transportation_costs_insert_access ON public.transportation_costs
FOR INSERT TO authenticated
WITH CHECK (public.has_factory_access() AND status='draft' AND expense_id IS NULL);

CREATE OR REPLACE FUNCTION public.create_branch_transfer(
  p_source_warehouse_id uuid,p_destination_warehouse_id uuid,p_branch_id uuid,
  p_transfer_mode text,p_transfer_date date,p_notes text,p_items jsonb
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
  v_user uuid:=auth.uid(); v_id uuid; v_item jsonb; v_product uuid; v_unit uuid;
  v_qty numeric; v_cost numeric; v_internal_price numeric; v_number bigint;
BEGIN
  IF v_user IS NULL OR NOT public.has_factory_access() THEN RAISE EXCEPTION 'غير مصرح لك بإنشاء تحويل للفرع'; END IF;
  IF p_transfer_mode NOT IN ('internal_sale','consignment','administrative') THEN RAISE EXCEPTION 'اختر طريقة تحويل صحيحة'; END IF;
  IF p_source_warehouse_id IS NULL OR p_destination_warehouse_id IS NULL OR p_source_warehouse_id=p_destination_warehouse_id THEN
    RAISE EXCEPTION 'اختر مخزنين مختلفين';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.warehouses WHERE id=p_source_warehouse_id AND is_active)
     OR NOT EXISTS(SELECT 1 FROM public.warehouses WHERE id=p_destination_warehouse_id AND is_active) THEN
    RAISE EXCEPTION 'يجب اختيار مخزنين نشطين';
  END IF;
  IF p_transfer_mode IN ('internal_sale','consignment') THEN
    IF p_branch_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.company_branches WHERE id=p_branch_id AND is_active AND branch_type='retail') THEN
      RAISE EXCEPTION 'اختر فرع بيع نشطاً';
    END IF;
    IF NOT EXISTS(SELECT 1 FROM public.warehouses WHERE id=p_destination_warehouse_id AND branch_id=p_branch_id) THEN
      RAISE EXCEPTION 'مخزن الاستلام غير مرتبط بفرع البيع المختار. اربط المخزن بالفرع أولاً.';
    END IF;
  ELSIF p_branch_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.company_branches WHERE id=p_branch_id AND is_active) THEN
    RAISE EXCEPTION 'الفرع المحدد غير نشط أو غير موجود';
  END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items)<>'array' OR jsonb_array_length(p_items)=0 THEN RAISE EXCEPTION 'أضف صنفاً واحداً على الأقل'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext('stock_transfer_number'));
  SELECT COALESCE(MAX(transfer_number),0)+1 INTO v_number FROM public.stock_transfers;
  INSERT INTO public.stock_transfers(transfer_number,source_warehouse_id,destination_warehouse_id,transfer_date,status,notes,created_by,transfer_mode,branch_id,settlement_status)
  VALUES(v_number,p_source_warehouse_id,p_destination_warehouse_id,COALESCE(p_transfer_date,current_date),'draft',NULLIF(BTRIM(p_notes),''),v_user,p_transfer_mode,p_branch_id,
    CASE WHEN p_transfer_mode='consignment' THEN 'pending' ELSE 'not_applicable' END) RETURNING id INTO v_id;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    v_product:=(v_item->>'product_id')::uuid; v_unit:=(v_item->>'unit_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
    v_cost:=NULLIF(v_item->>'unit_cost','')::numeric; v_internal_price:=NULLIF(v_item->>'internal_unit_price','')::numeric;
    IF v_qty IS NULL OR v_qty<=0 THEN RAISE EXCEPTION 'كمية التحويل يجب أن تكون أكبر من صفر'; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.products WHERE id=v_product AND is_active) THEN RAISE EXCEPTION 'يوجد صنف غير نشط أو غير موجود'; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.units WHERE id=v_unit AND is_active) THEN RAISE EXCEPTION 'وحدة القياس غير نشطة أو غير موجودة'; END IF;
    IF v_cost IS NOT NULL AND v_cost<0 THEN RAISE EXCEPTION 'تكلفة الوحدة لا يمكن أن تكون سالبة'; END IF;
    IF p_transfer_mode='internal_sale' AND (v_internal_price IS NULL OR v_internal_price<=0) THEN RAISE EXCEPTION 'أدخل سعر التحويل الداخلي لكل صنف في وضع البيع الداخلي'; END IF;
    IF v_internal_price IS NOT NULL AND v_internal_price<0 THEN RAISE EXCEPTION 'سعر التحويل الداخلي لا يمكن أن يكون سالباً'; END IF;
    INSERT INTO public.stock_transfer_items(stock_transfer_id,product_id,unit_id,quantity,unit_cost,internal_unit_price)
    VALUES(v_id,v_product,v_unit,v_qty,v_cost,v_internal_price);
  END LOOP;
  RETURN v_id;
END;
$function$;