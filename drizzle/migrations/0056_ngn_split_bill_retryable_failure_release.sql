-- Keep a definitively failed, uncollected reservation retryable.
-- The failed attempt and released hold remain auditable; a participant may
-- explicitly authorise a new attempt while the vendor settlement is open.
CREATE OR REPLACE FUNCTION public.release_failed_ngn_vendor_split_reservation(
  _payment_id uuid,
  _failure_reference text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _payment public.split_bill_participant_payments;
  _hold public.split_bill_settlement_holds;
  _ledger public.account_ledger;
  _settlement public.split_bill_settlements;
  _next_status text;
BEGIN
  IF _failure_reference IS NULL OR length(btrim(_failure_reference)) < 8
     OR length(_failure_reference) > 200 THEN
    RAISE EXCEPTION 'A valid failure reference is required';
  END IF;

  SELECT * INTO _payment
  FROM public.split_bill_participant_payments
  WHERE id=_payment_id
  FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status','unknown_payment'); END IF;
  IF _payment.status='failed' THEN
    RETURN jsonb_build_object('status','failed','payment_id',_payment.id,'duplicate',true);
  END IF;
  IF _payment.status <> 'reserved' OR _payment.ledger_id IS NULL THEN
    RAISE EXCEPTION 'Only a pending reservation can be released';
  END IF;

  SELECT * INTO _settlement
  FROM public.split_bill_settlements
  WHERE bill_id=_payment.bill_id
  FOR UPDATE;
  IF NOT FOUND OR _settlement.status NOT IN ('awaiting_payment','funding') THEN
    RAISE EXCEPTION 'Settlement is not accepting payment failures';
  END IF;

  SELECT * INTO _hold
  FROM public.split_bill_settlement_holds
  WHERE payment_id=_payment.id
  FOR UPDATE;
  IF NOT FOUND OR _hold.status <> 'reserved' THEN
    RAISE EXCEPTION 'Active settlement hold not found';
  END IF;

  SELECT * INTO _ledger
  FROM public.account_ledger
  WHERE id=_payment.ledger_id
  FOR UPDATE;
  IF NOT FOUND OR _ledger.status <> 'pending' OR _ledger.kind <> 'withdrawal'
     OR _ledger.user_id <> _payment.user_id OR _ledger.amount <> _payment.amount
     OR _ledger.currency <> 'NGN' THEN
    RAISE EXCEPTION 'Only a matching pending wallet reservation can be released';
  END IF;

  UPDATE public.account_ledger
  SET status='failed',updated_at=now()
  WHERE id=_ledger.id AND status='pending';
  UPDATE public.split_bill_settlement_holds
  SET status='released',released_at=now(),updated_at=now()
  WHERE id=_hold.id AND status='reserved';
  UPDATE public.split_bill_participant_payments
  SET status='failed',updated_at=now()
  WHERE id=_payment.id AND status='reserved';

  -- Keep the bill open for a fresh, explicit participant authorisation.
  -- Existing collected shares remain held in the settlement journal; the
  -- vendor cannot be paid unless every share is ultimately collected.
  IF EXISTS (
    SELECT 1 FROM public.split_bill_settlement_holds
    WHERE settlement_id=_settlement.id AND status IN ('reserved','collected')
      AND payment_id <> _payment.id
  ) OR _settlement.collected_amount > 0 THEN
    _next_status := 'funding';
  ELSE
    _next_status := 'awaiting_payment';
  END IF;

  UPDATE public.split_bill_settlements
  SET status=_next_status,updated_at=now()
  WHERE id=_settlement.id;
  UPDATE public.split_bills
  SET status='open',settlement_status=_next_status,updated_at=now()
  WHERE id=_payment.bill_id;

  RETURN jsonb_build_object(
    'status','released',
    'settlement_status',_next_status,
    'retry_allowed',true
  );
END;
$$;

REVOKE ALL ON FUNCTION public.release_failed_ngn_vendor_split_reservation(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.release_failed_ngn_vendor_split_reservation(uuid,text) TO service_role;
