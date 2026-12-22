-- The owner can record operational attendance and piece-rate output.
-- Payroll agreements, approvals, advances, loans and payments remain admin-only.
DROP POLICY IF EXISTS factory_operational_insert_attendance ON public.employee_attendance;
CREATE POLICY factory_operational_insert_attendance ON public.employee_attendance
FOR INSERT TO authenticated WITH CHECK (public.has_factory_access());
DROP POLICY IF EXISTS factory_operational_update_attendance ON public.employee_attendance;
CREATE POLICY factory_operational_update_attendance ON public.employee_attendance
FOR UPDATE TO authenticated USING (public.has_factory_access()) WITH CHECK (public.has_factory_access());
DROP POLICY IF EXISTS factory_operational_insert_employee_production ON public.employee_production;
CREATE POLICY factory_operational_insert_employee_production ON public.employee_production
FOR INSERT TO authenticated WITH CHECK (public.has_factory_access());
GRANT SELECT,INSERT,UPDATE ON public.employee_attendance TO authenticated;
GRANT SELECT,INSERT ON public.employee_production TO authenticated;