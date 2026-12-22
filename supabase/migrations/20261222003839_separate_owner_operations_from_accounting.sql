-- Separate operational permissions from accounting authorization.
-- Owners may execute the production workflow, while only admins may post
-- financial documents, adjust stock manually, or manage accounting records.

CREATE OR REPLACE FUNCTION public.has_factory_admin_access()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles
    WHERE id = auth.uid()
      AND role = 'admin'
  );
$function$;

CREATE OR REPLACE FUNCTION public.record_stock_movement(
    p_product_id uuid,
    p_warehouse_id uuid,
    p_unit_id uuid,
    p_movement_type text,
    p_quantity numeric,
    p_unit_cost numeric DEFAULT NULL::numeric,
    p_movement_date timestamp with time zone DEFAULT now(),
    p_notes text DEFAULT NULL::text,
    p_reference_id uuid DEFAULT NULL::uuid
)
RETURNS uuid
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
    v_movement_id uuid;
    v_incoming boolean;
BEGIN
    -- This helper is not directly executable by authenticated users.
    -- It is called by SECURITY DEFINER business workflows after their own
    -- role checks, so production operations can run for the owner role.
    IF NOT public.has_factory_access() THEN
        RAISE EXCEPTION 'غير مصرح لك بإجراء حركة مخزون';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر';
    END IF;

    IF p_movement_type NOT IN (
        'purchase', 'production_in', 'production_out', 'sale',
        'transfer_in', 'transfer_out', 'adjustment_in', 'adjustment_out',
        'return_in', 'return_out'
    ) THEN
        RAISE EXCEPTION 'نوع حركة المخزون غير صحيح';
    END IF;

    v_incoming := p_movement_type IN (
        'purchase', 'production_in', 'transfer_in', 'adjustment_in', 'return_in'
    );

    IF v_incoming THEN
        INSERT INTO public.stock_balances (
            product_id, warehouse_id, unit_id, quantity, updated_at
        )
        VALUES (
            p_product_id, p_warehouse_id, p_unit_id, p_quantity, now()
        )
        ON CONFLICT (product_id, warehouse_id, unit_id)
        DO UPDATE SET
            quantity = stock_balances.quantity + EXCLUDED.quantity,
            updated_at = now();
    ELSE
        UPDATE public.stock_balances
        SET quantity = quantity - p_quantity,
            updated_at = now()
        WHERE product_id = p_product_id
          AND warehouse_id = p_warehouse_id
          AND unit_id = p_unit_id
          AND quantity >= p_quantity;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'الرصيد غير كافٍ أو لا يوجد رصيد لهذا الصنف في المخزن';
        END IF;
    END IF;

    INSERT INTO public.stock_movements (
        product_id, warehouse_id, unit_id, movement_type, quantity,
        unit_cost, movement_date, notes, reference_id
    )
    VALUES (
        p_product_id, p_warehouse_id, p_unit_id, p_movement_type, p_quantity,
        p_unit_cost, COALESCE(p_movement_date, now()), p_notes, p_reference_id
    )
    RETURNING id INTO v_movement_id;

    RETURN v_movement_id;
END;
$function$;

-- Preserve authenticated access to the two authorization predicates used by RLS.
REVOKE ALL ON FUNCTION public.has_factory_admin_access() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_factory_admin_access() TO authenticated;

REVOKE ALL ON FUNCTION public.has_factory_access() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_factory_access() TO authenticated;

-- record_stock_movement already has no EXECUTE grant for authenticated users;
-- retain that restriction so clients cannot fabricate arbitrary stock events.
REVOKE ALL ON FUNCTION public.record_stock_movement(uuid,uuid,uuid,text,numeric,numeric,timestamp with time zone,text,uuid) FROM PUBLIC, anon, authenticated;
