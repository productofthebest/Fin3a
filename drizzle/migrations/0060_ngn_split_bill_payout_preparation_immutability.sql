-- Enforce the preparation snapshot as immutable. Future payout submission
-- must record its own attempt/result in a separate table; it must not rewrite
-- this preparation evidence.

CREATE OR REPLACE FUNCTION public.prevent_ngn_vendor_payout_preparation_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'Vendor payout preparation records are immutable';
END;
$$;

REVOKE ALL ON FUNCTION public.prevent_ngn_vendor_payout_preparation_mutation()
  FROM PUBLIC,anon,authenticated,service_role;

CREATE TRIGGER split_bill_vendor_payout_preparation_immutable
BEFORE UPDATE OR DELETE ON public.split_bill_vendor_payout_preparations
FOR EACH ROW EXECUTE FUNCTION public.prevent_ngn_vendor_payout_preparation_mutation();

COMMENT ON FUNCTION public.prevent_ngn_vendor_payout_preparation_mutation() IS
  'Rejects updates and deletes to payout preparation snapshots. Submission lifecycle belongs in a separate payout-attempt record.';
