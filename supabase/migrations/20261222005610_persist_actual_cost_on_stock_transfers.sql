CREATE OR REPLACE FUNCTION public.post_stock_transfer(p_stock_transfer_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
 v_user uuid:=auth.uid(); v_transfer public.stock_transfers%rowtype; v_item record; v_cost numeric;
BEGIN
 IF v_user IS NULL OR NOT public.has_factory_access() THEN RAISE EXCEPTION 'غير مصرح لك بترحيل التحويل المخزني'; END IF;
 SELECT * INTO v_transfer FROM public.stock_transfers WHERE id=p_stock_transfer_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'التحويل المخزني غير موجود'; END IF;
 IF v_transfer.status NOT IN ('draft','approved') THEN RAISE EXCEPTION 'حالة التحويل لا تسمح بالترحيل'; END IF;
 IF v_transfer.source_warehouse_id=v_transfer.destination_warehouse_id THEN RAISE EXCEPTION 'مخزن الصرف والاستلام يجب أن يكونا مختلفين'; END IF;
 FOR v_item IN SELECT * FROM public.stock_transfer_items WHERE stock_transfer_id=p_stock_transfer_id ORDER BY id FOR UPDATE LOOP
  v_cost:=v_item.unit_cost;
  IF v_cost IS NULL THEN
   SELECT COALESCE(SUM(sm.quantity*sm.unit_cost)/NULLIF(SUM(sm.quantity),0),0) INTO v_cost
   FROM public.stock_movements sm
   WHERE sm.product_id=v_item.product_id AND sm.warehouse_id=v_transfer.source_warehouse_id AND sm.unit_id=v_item.unit_id
    AND sm.movement_type IN ('purchase','production_in','return_in','transfer_in','adjustment_in') AND sm.unit_cost IS NOT NULL;
  END IF;
  IF v_cost IS NULL OR v_cost<=0 THEN RAISE EXCEPTION 'تعذر تحديد تكلفة الصنف في المخزن المصدر. أدخل تكلفة الوحدة في مسودة التحويل أولاً.'; END IF;
  UPDATE public.stock_transfer_items SET unit_cost=v_cost WHERE id=v_item.id;
  PERFORM public.record_stock_movement(v_item.product_id,v_transfer.source_warehouse_id,v_item.unit_id,'transfer_out',v_item.quantity,v_cost,
   v_transfer.transfer_date::timestamptz,'صرف تحويل رقم '||v_transfer.transfer_number,p_stock_transfer_id);
  PERFORM public.record_stock_movement(v_item.product_id,v_transfer.destination_warehouse_id,v_item.unit_id,'transfer_in',v_item.quantity,v_cost,
   v_transfer.transfer_date::timestamptz,'استلام تحويل رقم '||v_transfer.transfer_number,p_stock_transfer_id);
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM public.stock_transfer_items WHERE stock_transfer_id=p_stock_transfer_id) THEN RAISE EXCEPTION 'التحويل لا يحتوي على أصناف'; END IF;
 UPDATE public.stock_transfers SET status='posted',approved_by=v_user,approved_at=COALESCE(approved_at,now()),updated_at=now() WHERE id=p_stock_transfer_id;
 RETURN p_stock_transfer_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.post_stock_transfer(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.post_stock_transfer(uuid) TO authenticated;