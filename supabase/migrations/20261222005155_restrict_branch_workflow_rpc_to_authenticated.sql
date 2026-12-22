-- These RPCs authenticate and authorize the current user internally.
-- Remove the default PUBLIC/anon execute grant and expose them only to signed-in users.
REVOKE ALL ON FUNCTION public.create_branch_transfer(uuid,uuid,uuid,text,date,text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_branch_transfer(uuid,uuid,uuid,text,date,text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.record_branch_transfer_settlement(uuid,text,numeric,date,uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_branch_transfer_settlement(uuid,text,numeric,date,uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.link_transportation_cost_expense(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.link_transportation_cost_expense(uuid,uuid) TO authenticated;