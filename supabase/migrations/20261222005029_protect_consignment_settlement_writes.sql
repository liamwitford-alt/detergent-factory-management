-- Consignment settlement rows must be written only by the SECURITY DEFINER
-- settlement RPC, which also validates invoices and moves returned stock.
DROP POLICY IF EXISTS branch_transfer_settlements_insert_access ON public.branch_transfer_settlements;
REVOKE INSERT,UPDATE,DELETE ON public.branch_transfer_settlements FROM authenticated;
GRANT SELECT ON public.branch_transfer_settlements TO authenticated;