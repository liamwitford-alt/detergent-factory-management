-- RLS limits authenticated inserts to draft records; grant the SQL privileges
-- needed for the transportation register UI to read and create those drafts.
GRANT SELECT,INSERT ON public.transportation_costs TO authenticated;
GRANT USAGE,SELECT ON SEQUENCE public.transportation_costs_transport_number_seq TO authenticated;