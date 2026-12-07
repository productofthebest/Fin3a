-- Server-side NGN vendor Split Bill acceptance and wallet collection lifecycle.
-- No vendor payout is initiated by any function in this migration.

CREATE OR REPLACE FUNCTION public.respond_to_ngn_vendor_split_bill(
  _participant_id uuid,
  _decision text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _bill public.split_bills;
  _participant public.split_bill_participants;
  _settlement public.split_bill_settlements;
  _all_accepted boolean;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;
  IF _decision NOT IN ('accept','decline') THEN RAISE EXCEPTION 'Invalid decision'; END IF;

  SELECT b.* INTO _bill
  FROM public.split_bills b
  JOIN public.split_bill_participants p ON p.bill_id=b.id
  WHERE p.id=_participant_id AND p.user_id=auth.uid()
  FOR UPDATE OF b;
  IF NOT FOUND THEN RAISE EXCEPTION 'Participant request not found'; END IF;
  IF _bill.currency <> 'NGN' THEN RAISE EXCEPTION 'Vendor settlement is NGN only'; END IF;
  IF _bill.status <> 'open' THEN RAISE EXCEPTION 'Bill is not open'; END IF;

  SELECT * INTO _settlement
  FROM public.split_bill_settlements
  WHERE bill_id=_bill.id
  FOR UPDATE;
  IF NOT FOUND OR _bill.settlement_mode <> 'ngn_vendor' THEN
    RAISE EXCEPTION 'NGN vendor settlement is not configured';
  END IF;
  IF _settlement.status <> 'awaiting_acceptance' THEN
    RAISE EXCEPTION 'Acceptance period has ended';
  END IF;

  SELECT * INTO _participant
  FROM public.split_bill_participants
  WHERE id=_participant_id AND bill_id=_bill.id
  FOR UPDATE;

  IF _participant.acceptance_status <> 'pending' THEN
    RETURN jsonb_build_object('status',_participant.acceptance_status);
  END IF;

  IF _decision='decline' THEN
    UPDATE public.split_bill_participants
    SET acceptance_status='declined'
    WHERE id=_participant_id;
    UPDATE public.split_bill_settlements
    SET status='cancelled',updated_at=now()
    WHERE id=_settlement.id AND status='awaiting_acceptance';
    UPDATE public.split_bills
    SET settlement_status='cancelled',status='cancelled',updated_at=now()
    WHERE id=_bill.id;
    RETURN jsonb_build_object('status','cancelled');
  END IF;

  UPDATE public.split_bill_participants
  SET acceptance_status='accepted',accepted_at=now()
  WHERE id=_participant_id;

  SELECT NOT EXISTS (
    SELECT 1 FROM public.split_bill_participants
    WHERE bill_id=_bill.id AND acceptance_status <> 'accepted'
  ) INTO _all_accepted;

  IF _all_accepted THEN
    UPDATE public.split_bill_settlements
    SET status='awaiting_payment',updated_at=now()
    WHERE id=_settlement.id;
    UPDATE public.split_bills
    SET settlement_status='awaiting_payment',updated_at=now()
    WHERE id=_bill.id;
    RETURN jsonb_build_object('status','all_accepted','next_step','payment');
  END IF;

  RETURN jsonb_build_object('status','accepted','awaiting_others',true);
END;
$$;

REVOKE ALL ON FUNCTION public.respond_to_ngn_vendor_split_bill(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.respond_to_ngn_vendor_split_bill(uuid,text) TO authenticated;


-- Explicit participant action: authorisation and pending wallet reservation
-- happen in one transaction. Accepting a bill never calls this function.
CREATE OR REPLACE FUNCTION public.authorize_ngn_vendor_split_payment(
  _participant_id uuid,
  _idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _bill public.split_bills;
  _participant public.split_bill_participants;
  _settlement public.split_bill_settlements;
  _existing public.split_bill_participant_payments;
  _account_id uuid;
  _payment_id uuid;
  _ledger_id uuid;
  _available numeric(20,2);
  _amount numeric(20,2);
  _share_total numeric(20,2);
  _reference text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;
  IF _idempotency_key IS NULL OR length(btrim(_idempotency_key)) < 16
     OR length(_idempotency_key) > 200 THEN
    RAISE EXCEPTION 'A valid idempotency key is required';
  END IF;

  SELECT b.* INTO _bill
  FROM public.split_bills b
  JOIN public.split_bill_participants p ON p.bill_id=b.id
  WHERE p.id=_participant_id AND p.user_id=auth.uid()
  FOR UPDATE OF b;
  IF NOT FOUND OR _bill.settlement_mode <> 'ngn_vendor' OR _bill.currency <> 'NGN' THEN
    RAISE EXCEPTION 'NGN vendor Split Bill not found';
  END IF;
  IF _bill.status <> 'open' THEN RAISE EXCEPTION 'Bill is not open'; END IF;

  SELECT * INTO _settlement
  FROM public.split_bill_settlements
  WHERE bill_id=_bill.id
  FOR UPDATE;
  IF NOT FOUND OR _settlement.status NOT IN ('awaiting_payment','funding') THEN
    RAISE EXCEPTION 'Bill is not accepting payments';
  END IF;

  SELECT * INTO _participant
  FROM public.split_bill_participants
  WHERE id=_participant_id AND bill_id=_bill.id
  FOR UPDATE;
  IF _participant.user_id <> auth.uid() OR _participant.acceptance_status <> 'accepted' THEN
    RAISE EXCEPTION 'You must accept this bill before authorising payment';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.split_bill_participants
    WHERE bill_id=_bill.id AND acceptance_status <> 'accepted'
  ) THEN
    RAISE EXCEPTION 'Every participant must accept before payment begins';
  END IF;

  SELECT COALESCE(sum(amount),0)::numeric(20,2) INTO _share_total
  FROM public.split_bill_participants WHERE bill_id=_bill.id;
  IF _share_total <> _bill.total_amount OR _settlement.expected_amount <> _bill.total_amount THEN
    RAISE EXCEPTION 'Split shares do not equal the bill total';
  END IF;

  SELECT * INTO _existing
  FROM public.split_bill_participant_payments
  WHERE participant_id=_participant.id
  FOR UPDATE;
  IF FOUND THEN
    IF _existing.user_id <> auth.uid() OR _existing.idempotency_key <> _idempotency_key THEN
      RAISE EXCEPTION 'A payment attempt already exists for this participant';
    END IF;
    RETURN jsonb_build_object('status',_existing.status,'payment_id',_existing.id);
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.split_bill_participant_payments
    WHERE idempotency_key=_idempotency_key
  ) THEN
    RAISE EXCEPTION 'Idempotency key conflict';
  END IF;

  _amount := round(_participant.amount,2);
  IF _amount <= 0 OR _amount <> _participant.amount THEN
    RAISE EXCEPTION 'Participant share must be a positive NGN amount with two decimals';
  END IF;

  SELECT id INTO _account_id
  FROM public.accounts
  WHERE user_id=auth.uid() AND currency='NGN'
  FOR UPDATE;
  IF _account_id IS NULL THEN
    RETURN jsonb_build_object('status','no_ngn_wallet');
  END IF;

  SELECT COALESCE(sum(
    CASE WHEN kind IN ('deposit','transfer_in','swap_in') THEN amount ELSE -amount END
  ),0)::numeric(20,2)
  INTO _available
  FROM public.account_ledger
  WHERE account_id=_account_id
    AND status IN ('completed','pending')
    AND NOT (status='pending' AND kind IN ('deposit','transfer_in','swap_in'));

  IF _available < _amount THEN
    RETURN jsonb_build_object('status','insufficient_funds','available',_available);
  END IF;

  INSERT INTO public.split_bill_participant_payments(
    bill_id,participant_id,user_id,amount,idempotency_key,status
  ) VALUES (
    _bill.id,_participant.id,auth.uid(),_amount,_idempotency_key,'awaiting_authorisation'
  ) RETURNING id INTO _payment_id;

  _reference := 'F3SB-' || replace(_payment_id::text,'-','');
  INSERT INTO public.account_ledger(
    user_id,account_id,kind,status,amount,currency,reference,provider,provider_ref
  ) VALUES (
    auth.uid(),_account_id,'withdrawal','pending',_amount,'NGN',
    'NGN vendor Split Bill reservation','fin3a_split_bill_hold',_reference
  ) RETURNING id INTO _ledger_id;

  UPDATE public.split_bill_participant_payments
  SET status='reserved',ledger_id=_ledger_id,authorised_at=now(),updated_at=now()
  WHERE id=_payment_id;

  UPDATE public.split_bill_participants
  SET payment_authorized_at=now()
  WHERE id=_participant.id AND payment_authorized_at IS NULL;

  INSERT INTO public.split_bill_settlement_holds(
    settlement_id,bill_id,participant_id,payment_id,user_id,
    account_id,wallet_ledger_id,amount,currency,status
  ) VALUES (
    _settlement.id,_bill.id,_participant.id,_payment_id,auth.uid(),
    _account_id,_ledger_id,_amount,'NGN','reserved'
  );

  UPDATE public.split_bill_settlements
  SET status='funding',updated_at=now()
  WHERE id=_settlement.id AND status IN ('awaiting_payment','funding');
  UPDATE public.split_bills
  SET settlement_status='funding',updated_at=now()
  WHERE id=_bill.id;

  RETURN jsonb_build_object(
    'status','reserved',
    'payment_id',_payment_id,
    'amount',_amount,
    'currency','NGN'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.authorize_ngn_vendor_split_payment(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.authorize_ngn_vendor_split_payment(uuid,text) TO authenticated;


-- Called only by trusted server reconciliation after verifying that the
-- wallet reservation is still pending. This confirms collection into the
-- settlement liability ledger; it does not pay the vendor.
CREATE OR REPLACE FUNCTION public.confirm_ngn_vendor_split_collection(
  _payment_id uuid,
  _confirmation_reference text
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
  _new_collected numeric(20,2);
BEGIN
  IF _confirmation_reference IS NULL OR length(btrim(_confirmation_reference)) < 8
     OR length(_confirmation_reference) > 200 THEN
    RAISE EXCEPTION 'A valid collection confirmation reference is required';
  END IF;

  SELECT * INTO _payment
  FROM public.split_bill_participant_payments
  WHERE id=_payment_id
  FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status','unknown_payment'); END IF;
  IF _payment.status='collected' THEN
    RETURN jsonb_build_object('status','collected','payment_id',_payment.id);
  END IF;
  IF _payment.status <> 'reserved' OR _payment.ledger_id IS NULL THEN
    RAISE EXCEPTION 'Payment is not reserved';
  END IF;

  SELECT * INTO _settlement
  FROM public.split_bill_settlements
  WHERE bill_id=_payment.bill_id
  FOR UPDATE;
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
  IF NOT FOUND OR _ledger.status <> 'pending'
     OR _ledger.kind <> 'withdrawal'
     OR _ledger.user_id <> _payment.user_id
     OR _ledger.account_id <> _hold.account_id
     OR _ledger.amount <> _payment.amount
     OR _ledger.currency <> 'NGN' THEN
    RAISE EXCEPTION 'Wallet reservation does not match the payment';
  END IF;

  _new_collected := _settlement.collected_amount + _payment.amount;
  IF _new_collected > _settlement.expected_amount THEN
    RAISE EXCEPTION 'Collection would exceed the expected bill amount';
  END IF;

  UPDATE public.account_ledger
  SET status='completed',updated_at=now()
  WHERE id=_ledger.id AND status='pending';
  UPDATE public.split_bill_settlement_holds
  SET status='collected',collected_at=now(),updated_at=now()
  WHERE id=_hold.id AND status='reserved';
  UPDATE public.split_bill_participant_payments
  SET status='collected',collected_at=now(),updated_at=now()
  WHERE id=_payment.id AND status='reserved';

  INSERT INTO public.split_bill_settlement_ledger(
    settlement_id,bill_id,hold_id,entry_type,direction,amount,currency,
    idempotency_key,provider_reference
  ) VALUES (
    _settlement.id,_payment.bill_id,_hold.id,'participant_collection','credit',
    _payment.amount,'NGN','split-bill-collection:' || _payment.id::text,
    _confirmation_reference
  );

  UPDATE public.split_bill_settlements
  SET collected_amount=_new_collected,
      status=CASE WHEN _new_collected=_settlement.expected_amount THEN 'funded' ELSE 'funding' END,
      funded_at=CASE WHEN _new_collected=_settlement.expected_amount THEN now() ELSE NULL END,
      updated_at=now()
  WHERE id=_settlement.id;
  IF _new_collected=_settlement.expected_amount THEN
    UPDATE public.split_bills
    SET settlement_status='funded',updated_at=now()
    WHERE id=_payment.bill_id;
  END IF;

  RETURN jsonb_build_object(
    'status',CASE WHEN _new_collected=_settlement.expected_amount THEN 'fully_funded' ELSE 'collected' END,
    'collected_amount',_new_collected,
    'expected_amount',_settlement.expected_amount
  );
END;
$$;

REVOKE ALL ON FUNCTION public.confirm_ngn_vendor_split_collection(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_ngn_vendor_split_collection(uuid,text) TO service_role;


-- Release only an uncollected pending reservation after trusted server-side
-- failure verification. A completed wallet debit must never be released here.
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
    RETURN jsonb_build_object('status','failed','payment_id',_payment.id);
  END IF;
  IF _payment.status <> 'reserved' OR _payment.ledger_id IS NULL THEN
    RAISE EXCEPTION 'Only a pending reservation can be released';
  END IF;

  SELECT * INTO _settlement
  FROM public.split_bill_settlements
  WHERE bill_id=_payment.bill_id
  FOR UPDATE;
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
  IF NOT FOUND OR _ledger.status <> 'pending' THEN
    RAISE EXCEPTION 'Only a pending wallet reservation can be released';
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

  -- If nobody's money has been collected, the failed reservation safely
  -- cancels the bill. If money was already collected, leave the settlement
  -- blocked for the separate, audited refund workflow; never pay the vendor.
  IF _settlement.collected_amount=0 THEN
    UPDATE public.split_bill_settlements
    SET status='cancelled',updated_at=now()
    WHERE id=_settlement.id AND status IN ('awaiting_payment','funding');
    UPDATE public.split_bills
    SET status='cancelled',settlement_status='cancelled',updated_at=now()
    WHERE id=_payment.bill_id;
  END IF;

  RETURN jsonb_build_object(
    'status','released',
    'settlement_status',CASE WHEN _settlement.collected_amount=0 THEN 'cancelled' ELSE 'blocked_pending_refund' END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.release_failed_ngn_vendor_split_reservation(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.release_failed_ngn_vendor_split_reservation(uuid,text) TO service_role;
