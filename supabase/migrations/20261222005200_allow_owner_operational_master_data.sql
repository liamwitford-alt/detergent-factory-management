-- The owner can maintain operational master data (customers, suppliers,
-- warehouses and employee profiles) but cannot delete records or post journals.
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['customers','suppliers','warehouses'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS factory_operational_insert ON public.%I',t);
    EXECUTE format('CREATE POLICY factory_operational_insert ON public.%I FOR INSERT TO authenticated WITH CHECK (public.has_factory_access())',t);
    EXECUTE format('DROP POLICY IF EXISTS factory_operational_update ON public.%I',t);
    EXECUTE format('CREATE POLICY factory_operational_update ON public.%I FOR UPDATE TO authenticated USING (public.has_factory_access()) WITH CHECK (public.has_factory_access())',t);
    EXECUTE format('GRANT SELECT,INSERT,UPDATE ON public.%I TO authenticated',t);
  END LOOP;
END $$;
DROP POLICY IF EXISTS factory_owner_update_employees ON public.employees;
CREATE POLICY factory_owner_update_employees ON public.employees
FOR UPDATE TO authenticated USING (public.has_factory_access())
WITH CHECK (public.has_factory_access());
GRANT SELECT,INSERT,UPDATE ON public.employees TO authenticated;