-- Bind each NGN vendor settlement to its exact verified beneficiary.
-- Beneficiary metadata is immutable once registered; replacement requires a new bill.

ALTER TABLE public.split_bill_settlements
  ADD COLUMN vendor_beneficiary_id uuid
    REFERENCES public.split_bill_vendor_beneficiaries(id) ON DELETE RESTRICT;

-- Preserve the exact destination for any pre-existing beneficiary records.
UPDATE public.split_bill_settlements s
SET vendor_beneficiary_id = b.id
FROM public.split_bill_vendor_beneficiaries b
WHERE b.bill_id = s.bill_id
  AND s.vendor_beneficiary_id IS NULL;

CREATE OR REPLACE FUNCTION public.bind_ngn_vendor_split_beneficiary()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.split_bill_settlements
  SET vendor_beneficiary_id = NEW.id,
      updated_at = now()
  WHERE bill_id = NEW.bill_id
    AND vendor_beneficiary_id IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Vendor settlement is missing or already bound to a beneficiary';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.bind_ngn_vendor_split_beneficiary() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER split_bill_vendor_beneficiary_bind_settlement
  AFTER INSERT ON public.split_bill_vendor_beneficiaries
  FOR EACH ROW EXECUTE FUNCTION public.bind_ngn_vendor_split_beneficiary();

CREATE OR REPLACE FUNCTION public.prevent_ngn_vendor_beneficiary_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'Verified vendor beneficiary records are immutable; create a new bill to change the destination';
END;
$$;

REVOKE ALL ON FUNCTION public.prevent_ngn_vendor_beneficiary_mutation() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER split_bill_vendor_beneficiary_immutable
  BEFORE UPDATE OR DELETE ON public.split_bill_vendor_beneficiaries
  FOR EACH ROW EXECUTE FUNCTION public.prevent_ngn_vendor_beneficiary_mutation();

CREATE OR REPLACE FUNCTION public.prevent_ngn_vendor_settlement_beneficiary_rebind()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF OLD.vendor_beneficiary_id IS NOT NULL
     AND NEW.vendor_beneficiary_id IS DISTINCT FROM OLD.vendor_beneficiary_id THEN
    RAISE EXCEPTION 'Vendor settlement beneficiary binding is immutable';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.prevent_ngn_vendor_settlement_beneficiary_rebind() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER split_bill_settlement_beneficiary_immutable
  BEFORE UPDATE OF vendor_beneficiary_id ON public.split_bill_settlements
  FOR EACH ROW EXECUTE FUNCTION public.prevent_ngn_vendor_settlement_beneficiary_rebind();

COMMENT ON COLUMN public.split_bill_settlements.vendor_beneficiary_id IS
  'Immutable FK snapshot of the verified NGN vendor destination registered for this settlement.';
