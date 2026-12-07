-- Finalize an NGN vendor settlement only from a database-validated successful attempt.
-- This function records settlement completion; it never submits a provider transfer.

-- A private transaction-scoped capability prevents service_role table grants
-- from bypassing the guarded finalization function with direct UPDATE statements.
CREATE TABLE public.ngn_vendor_settlement_finalization_guards (
  transaction_id bigint NOT NULL,
  settlement_id uuid NOT NULL,
  bill_id uuid NOT NULL,
  PRIMARY KEY (transaction_id, settlement_id)
);
REVOKE ALL ON public.ngn_vendor_settlement_finalization_guards
  FROM PUBLIC, anon, authenticated, service_role;
ALTER TABLE public.ngn_vendor_settlement_finalization_guards ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.guard_ngn_vendor_settlement_completion()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $guard$
DECLARE
  _is_completing boolean;
  _authorized boolean;
BEGIN
  IF TG_TABLE_NAME = 'split_bill_settlements' THEN
    _is_completing := NEW.status = 'completed'
      AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'completed');
    IF _is_completing THEN
      SELECT EXISTS (
        SELECT 1 FROM public.ngn_vendor_settlement_finalization_guards g
        WHERE g.transaction_id = txid_current()
          AND g.settlement_id = NEW.id
          AND g.bill_id = NEW.bill_id
      ) INTO _authorized;
    END IF;
  ELSE
    _is_completing := NEW.settlement_status = 'completed'
      AND (TG_OP = 'INSERT' OR OLD.settlement_status IS DISTINCT FROM 'completed');
    IF _is_completing THEN
      SELECT EXISTS (
        SELECT 1 FROM public.ngn_vendor_settlement_finalization_guards g
        WHERE g.transaction_id = txid_current()
          AND g.bill_id = NEW.id
      ) INTO _authorized;
    END IF;
  END IF;

  IF _is_completing AND NOT COALESCE(_authorized, false) THEN
    RAISE EXCEPTION 'Vendor settlement completion requires guarded database finalization';
  END IF;
  RETURN NEW;
END;
$guard$;
REVOKE ALL ON FUNCTION public.guard_ngn_vendor_settlement_completion()
  FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER split_bill_settlement_completion_guard
BEFORE INSERT OR UPDATE ON public.split_bill_settlements
FOR EACH ROW EXECUTE FUNCTION public.guard_ngn_vendor_settlement_completion();

CREATE TRIGGER split_bill_completion_guard
BEFORE INSERT OR UPDATE ON public.split_bills
FOR EACH ROW EXECUTE FUNCTION public.guard_ngn_vendor_settlement_completion();

CREATE OR REPLACE FUNCTION public.finalize_ngn_vendor_split_settlement(
  _settlement_id uuid,
  _attempt_id uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  _settlement public.split_bill_settlements;
  _attempt public.split_bill_vendor_payout_attempts;
  _preparation public.split_bill_vendor_payout_preparations;
  _bill public.split_bills;
BEGIN
  IF COALESCE(auth.role(), '') <> 'service_role' THEN
    RAISE EXCEPTION 'Service role required';
  END IF;
  IF _settlement_id IS NULL OR _attempt_id IS NULL THEN
    RAISE EXCEPTION 'Settlement and payout attempt identifiers are required';
  END IF;

  -- A single lock order (settlement -> attempt -> preparation -> bill)
  -- serializes concurrent finalization calls for this settlement.
  SELECT * INTO _settlement
  FROM public.split_bill_settlements
  WHERE id = _settlement_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Vendor settlement not found';
  END IF;
  IF _settlement.status <> 'funded' OR _settlement.completed_at IS NOT NULL THEN
    RAISE EXCEPTION 'Only a funded, uncompleted settlement can be finalized';
  END IF;

  SELECT * INTO _attempt
  FROM public.split_bill_vendor_payout_attempts
  WHERE id = _attempt_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Vendor payout attempt not found';
  END IF;

  SELECT * INTO _preparation
  FROM public.split_bill_vendor_payout_preparations
  WHERE id = _attempt.preparation_id
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Immutable payout preparation not found';
  END IF;

  SELECT * INTO _bill
  FROM public.split_bills
  WHERE id = _settlement.bill_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Vendor settlement bill not found';
  END IF;

  IF _preparation.settlement_id <> _settlement.id
     OR _preparation.bill_id <> _settlement.bill_id
     OR _preparation.beneficiary_id <> _settlement.vendor_beneficiary_id THEN
    RAISE EXCEPTION 'Payout attempt preparation does not belong to this settlement';
  END IF;

  IF _attempt.status <> 'successful'
     OR _attempt.successful_at IS NULL
     OR _attempt.provider_reference IS NULL
     OR btrim(_attempt.provider_reference) = ''
     OR _attempt.provider_reference IS DISTINCT FROM _preparation.payout_reference
     OR _attempt.provider_transfer_id IS NULL
     OR btrim(_attempt.provider_transfer_id) = '' THEN
    RAISE EXCEPTION 'A verified successful provider attempt matching the prepared payout reference is required';
  END IF;

  IF _preparation.currency <> 'NGN'
     OR _settlement.currency <> 'NGN'
     OR _bill.currency <> 'NGN'
     OR _preparation.amount <> _settlement.expected_amount
     OR _settlement.collected_amount <> _settlement.expected_amount
     OR _bill.total_amount <> _settlement.expected_amount
     OR _settlement.funded_at IS NULL
     OR _bill.settlement_mode <> 'ngn_vendor'
     OR _bill.settlement_status <> 'funded'
     OR _bill.status <> 'open' THEN
    RAISE EXCEPTION 'Funded NGN settlement does not match immutable payout preparation';
  END IF;

  -- The successful transition function has already compared the provider
  -- evidence to this attempt's reference and the preparation's exact amount.
  -- Recheck persisted evidence here rather than accepting caller-supplied values.
  IF NOT EXISTS (
    SELECT 1
    FROM public.split_bill_vendor_payout_attempts a
    WHERE a.id = _attempt.id
      AND a.preparation_id = _preparation.id
      AND a.status = 'successful'
      AND a.provider_reference = _attempt.provider_reference
      AND a.provider_transfer_id = _attempt.provider_transfer_id
      AND a.successful_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Persisted successful payout evidence is invalid';
  END IF;

  INSERT INTO public.ngn_vendor_settlement_finalization_guards(
    transaction_id, settlement_id, bill_id
  ) VALUES (txid_current(), _settlement.id, _bill.id);

  UPDATE public.split_bill_settlements
  SET status = 'completed',
      payout_reference = _attempt.provider_reference,
      provider_transfer_id = _attempt.provider_transfer_id,
      payout_submitted_at = COALESCE(payout_submitted_at, _attempt.submitting_at, _attempt.queued_at),
      completed_at = now(),
      updated_at = now()
  WHERE id = _settlement.id
    AND status = 'funded'
    AND completed_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Settlement was concurrently finalized';
  END IF;

  UPDATE public.split_bills
  SET settlement_status = 'completed',
      updated_at = now()
  WHERE id = _bill.id
    AND settlement_status = 'funded'
    AND status = 'open';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Bill was not eligible for settlement completion';
  END IF;

  DELETE FROM public.ngn_vendor_settlement_finalization_guards
  WHERE transaction_id = txid_current()
    AND settlement_id = _settlement.id;

  RETURN jsonb_build_object(
    'status', 'completed',
    'settlement_id', _settlement.id,
    'bill_id', _bill.id,
    'attempt_id', _attempt.id,
    'provider_reference', _attempt.provider_reference,
    'provider_transfer_id', _attempt.provider_transfer_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.finalize_ngn_vendor_split_settlement(uuid,uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.finalize_ngn_vendor_split_settlement(uuid,uuid)
  TO service_role;

COMMENT ON FUNCTION public.finalize_ngn_vendor_split_settlement(uuid,uuid) IS
  'Completes a funded NGN vendor settlement only after validating its immutable preparation and persisted successful payout-attempt evidence. Does not submit transfers.';
