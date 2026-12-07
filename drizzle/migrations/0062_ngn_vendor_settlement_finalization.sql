-- Finalize an NGN vendor settlement only from a database-validated successful attempt.
-- This function records settlement completion; it never submits a provider transfer.

CREATE OR REPLACE FUNCTION public.finalize_ngn_vendor_split_settlement(
  _settlement_id uuid,
  _attempt_id uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _settlement public.split_bill_settlements;
  _attempt public.split_bill_vendor_payout_attempts;
  _preparation public.split_bill_vendor_payout_preparations;
  _bill public.split_bills;
BEGIN
  IF auth.role() <> 'service_role' THEN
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
     OR _attempt.provider_transfer_id IS NULL
     OR btrim(_attempt.provider_transfer_id) = '' THEN
    RAISE EXCEPTION 'A verified successful provider attempt is required';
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
