-- Safe cancellation of erroneous manual stock-in entries.
-- The original movement remains in the ledger and is marked voided; a linked
-- compensating movement reverses its quantity. Later dependent movements block cancellation.
alter table public.stock_movements
  add column if not exists voided_at timestamptz,
  add column if not exists voided_by uuid references auth.users(id),
  add column if not exists void_reason text,
  add column if not exists void_reversal_movement_id uuid references public.stock_movements(id);

create or replace function public.void_erroneous_stock_entry(
  p_stock_movement_id uuid,
  p_reason text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_movement public.stock_movements%rowtype;
  v_balance numeric;
  v_ledger_qty numeric;
  v_reversal_id uuid;
  v_note text;
begin
  if auth.uid() is null or not public.has_factory_access() then
    raise exception 'غير مصرح لك بإلغاء إدخال مخزون';
  end if;
  if nullif(btrim(p_reason), '') is null then
    raise exception 'سبب الإلغاء مطلوب لحفظ سجل المراجعة';
  end if;

  select * into v_movement
  from public.stock_movements
  where id = p_stock_movement_id
  for update;

  if not found then
    raise exception 'حركة المخزون غير موجودة';
  end if;
  if v_movement.movement_type <> 'adjustment_in'
     or v_movement.reference_type is not null
     or v_movement.reference_id is not null then
    raise exception 'يسمح بإلغاء إدخالات التسوية اليدوية الواردة فقط؛ عالج الفواتير والإنتاج والتحويلات من مستنداتها الأصلية';
  end if;
  if v_movement.voided_at is not null then
    raise exception 'تم إلغاء هذا الإدخال من قبل';
  end if;

  -- Lock the balance row before checking the ledger. Stock movement writers
  -- update this same row, so concurrent receipts/issues must finish first.
  select sb.quantity into v_balance
  from public.stock_balances sb
  where sb.product_id = v_movement.product_id
    and sb.warehouse_id = v_movement.warehouse_id
    and sb.unit_id = v_movement.unit_id
  for update;

  if not found or v_balance < v_movement.quantity then
    raise exception 'الرصيد الحالي لا يسمح بعكس هذه الكمية؛ لم يتم إجراء أي تغيير';
  end if;

  -- Re-check after acquiring the balance lock to avoid a concurrent movement
  -- slipping between the dependency check and the reversal.
  if exists (
    select 1
    from public.stock_movements later
    where later.product_id = v_movement.product_id
      and later.warehouse_id = v_movement.warehouse_id
      and later.unit_id = v_movement.unit_id
      and later.id <> v_movement.id
      and later.created_at > v_movement.created_at
  ) then
    raise exception 'لا يمكن إلغاء هذا الإدخال لوجود حركات مخزون لاحقة للصنف نفسه في هذا المخزن. راجع الحركات أو استخدم تصحيح الرصيد.';
  end if;
    raise exception 'الرصيد الحالي لا يسمح بعكس هذه الكمية؛ لم يتم إجراء أي تغيير';
  end if;

  select coalesce(sum(case
    when sm.movement_type in ('purchase','production_in','transfer_in','adjustment_in','return_in') then sm.quantity
    when sm.movement_type in ('production_out','sale','transfer_out','adjustment_out','return_out') then -sm.quantity
    else 0 end), 0)
  into v_ledger_qty
  from public.stock_movements sm
  where sm.product_id = v_movement.product_id
    and sm.warehouse_id = v_movement.warehouse_id
    and sm.unit_id = v_movement.unit_id;

  if abs(coalesce(v_ledger_qty,0) - v_balance) > 0.0001 then
    raise exception 'سجل الحركات لا يطابق الرصيد الحالي؛ أوقفنا الإلغاء لحماية بيانات المخزون';
  end if;

  v_note := 'عكس إدخال مخزون ملغي #' || v_movement.id::text || ' — ' || btrim(p_reason);
  v_reversal_id := public.record_stock_movement(
    v_movement.product_id,
    v_movement.warehouse_id,
    v_movement.unit_id,
    'adjustment_out',
    v_movement.quantity,
    v_movement.unit_cost,
    now(),
    v_note,
    v_movement.id
  );

  update public.stock_movements
  set voided_at = now(),
      voided_by = auth.uid(),
      void_reason = btrim(p_reason),
      void_reversal_movement_id = v_reversal_id
  where id = v_movement.id;

  return v_reversal_id;
end;
$function$;

revoke execute on function public.void_erroneous_stock_entry(uuid,text) from public, anon;
grant execute on function public.void_erroneous_stock_entry(uuid,text) to authenticated;
