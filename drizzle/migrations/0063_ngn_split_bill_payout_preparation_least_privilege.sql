-- Keep the immutable preparation snapshot read-only to the service role.
-- The SECURITY DEFINER preparation RPC owns the insert path; the API only reads.
REVOKE ALL ON TABLE public.split_bill_vendor_payout_preparations FROM service_role;
GRANT SELECT ON TABLE public.split_bill_vendor_payout_preparations TO service_role;

-- Row-level UPDATE/DELETE triggers do not fire for TRUNCATE. Block it explicitly
-- as defense in depth, including for table owners that retain TRUNCATE privilege.
CREATE TRIGGER split_bill_vendor_payout_preparation_no_truncate
BEFORE TRUNCATE ON public.split_bill_vendor_payout_preparations
FOR EACH STATEMENT
EXECUTE FUNCTION public.prevent_ngn_vendor_payout_preparation_mutation();
