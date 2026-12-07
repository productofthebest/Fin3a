-- Refund and retry lifecycle for NGN vendor Split Bills.
-- Refunds are internal wallet credits (transfer_in), never vendor payouts.
-- A new payment row represents each retry; prior attempts remain auditable.

ALTER TABLE public.split_bill_participant_payments
  DROP CONSTRAINT IF EXISTS split_bill_participant_payments_participant_id_key;

ALTER TABLE public.split_bill_settlements
  ADD COLUMN abort_reference text UNIQUE;

ALTER TABLE public.split_bill_settlement_holds
  ADD COLUMN refund_ledger_id uuid UNIQUE
    REFERENCES public.account_ledger(id) ON DELETE RESTRICT;

ALTER TABLE public.split_bill_settlement_holds
  ADD CONSTRAINT split_bill_hold_refund_ledger_state_check
  CHECK ((status='refunded') = (refund_ledger_id IS NOT NULL));

-- Validate both sides of a hold. The original debit remains immutable evidence
-- of the participant collection; a refund is a separate completed wallet credit.
CREATE OR REPLACE FUNCTION public.validate_split_bill_settlement_hold()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.accounts a
    JOIN public.account_ledger l
      ON l.account_id=a.id AND l.user_id=a.user_id AND l.currency=a.currency
    JOIN public.split_bill_participant_payments p
      ON p.id=NEW.payment_id AND p.bill_id=NEW.bill_id
     AND p.participant_id=NEW.participant_id AND p.user_id=NEW.user_id
    WHERE a.id=NEW.account_id AND a.user_id=NEW.user_id AND a.currency='NGN'
      AND l.id=NEW.wallet_ledger_id AND l.kind='withdrawal'
      AND l.amount=NEW.amount AND l.currency='NGN'
      AND p.amount=NEW.amount
  ) THEN
    RAISE EXCEPTION 'Settlement hold must match the participant NGN wallet reservation';
  END IF;

  IF NEW.status='refunded' AND NOT EXISTS (
    SELECT 1 FROM public.account_ledger r
    WHERE r.id=NEW.refund_ledger_id
      AND r.account_id=NEW.account_id
      AND r.user_id=NEW.user_id
      AND r.kind='transfer_in'
      AND r.status='completed'
      AND r.amount=NEW.amount
      AND r.currency='NGN'
      AND r.provider='fin3a_split_bill_refund'
  ) THEN
    RAISE EXCEPTION 'Refunded hold must link to its completed NGN wallet credit';
  END IF;
  RETURN NEW;
END;
$$;

-- Re-authorisation creates a new payment attempt only after the previous
-- attempt is definitively failed. An active or collected attempt is idempotent.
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
  FROM public.split_bill_settlements WHERE bill_id=_bill.id FOR UPDATE;
  IF NOT FOUND OR _settlement.status NOT IN ('awaiting_payment','funding') THEN
    RAISE EXCEPTION 'Bill is not accepting or retrying payments';
  END IF;

  SELECT * INTO _participant
  FROM public.split_bill_participants
  WHERE id=_participant_id AND bill_id=_bill.id
  FOR UPDATE;
  IF _participant.user_id <> auth.uid() OR _participant.acceptance_status <> 'accepted' THEN
    RAISE EXCEPTION 'You must accept this bill before authorising payment';
  END IF;
  IF EXISTS (SELECT 1 FROM public.split_bill_participants
             WHERE bill_id=_bill.id AND acceptance_status <> 'accepted') THEN
    RAISE EXCEPTION 'Every participant must accept before payment begins';
  END IF;

  SELECT COALESCE(sum(amount),0)::numeric(20,2) INTO _share_total
  FROM public.split_bill_participants WHERE bill_id=_bill.id;
  IF _share_total <> _bill.total_amount OR _settlement.expected_amount <> _bill.total_amount THEN
    RAISE EXCEPTION 'Split shares do not equal the bill total';
  END IF;

  SELECT * INTO _existing
  FROM public.split_bill_participant_payments
  WHERE idempotency_key=_idempotency_key;
  IF FOUND THEN
    IF _existing.user_id <> auth.uid() OR _existing.participant_id <> _participant.id THEN
      RAISE EXCEPTION 'Idempotency key conflict';
    END IF;
    RETURN jsonb_build_object('status',_existing.status,'payment_id',_existing.id,'duplicate',true);
  END IF;

  SELECT * INTO _existing
  FROM public.split_bill_participant_payments
  WHERE participant_id=_participant.id
  ORDER BY created_at DESC,id DESC LIMIT 1
  FOR UPDATE;
  IF FOUND AND _existing.status IN ('reserved','collected','awaiting_authorisation') THEN
    RETURN jsonb_build_object('status',_existing.status,'payment_id',_existing.id,'duplicate',true);
  END IF;
  IF FOUND AND _existing.status NOT IN ('failed','refunded') THEN
    RAISE EXCEPTION 'Previous payment attempt is not in a retryable state';
  END IF;

  _amount := round(_participant.amount,2);
  IF _amount <= 0 OR _amount <> _participant.amount THEN
    RAISE EXCEPTION 'Participant share must be a positive NGN amount with two decimals';
  END IF;

  SELECT id INTO _account_id
  FROM public.accounts WHERE user_id=auth.uid() AND currency='NGN' FOR UPDATE;
  IF _account_id IS NULL THEN RETURN jsonb_build_object('status','no_ngn_wallet'); END IF;

  SELECT COALESCE(sum(
    CASE WHEN kind IN ('deposit','transfer_in','swap_in') THEN amount ELSE -amount END
  ),0)::numeric(20,2)
  INTO _available
  FROM public.account_ledger
  WHERE account_id=_account_id AND status IN ('completed','pending')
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

  UPDATE public.split_bill_settlements SET status='funding',updated_at=now()
  WHERE id=_settlement.id AND status IN ('awaiting_payment','funding');
  UPDATE public.split_bills SET settlement_status='funding',updated_at=now()
  WHERE id=_bill.id;

  RETURN jsonb_build_object('status','reserved','payment_id',_payment_id,
                            'amount',_amount,'currency','NGN');
END;
$$;
REVOKE ALL ON FUNCTION public.authorize_ngn_vendor_split_payment(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.authorize_ngn_vendor_split_payment(uuid,text) TO authenticated;


-- Refund one successfully collected participant share. Called only by the
-- trusted service after the bill is explicitly aborted and wallet credit is
-- authorised by the refund workflow. A completed debit is never "released".
CREATE OR REPLACE FUNCTION public.refund_ngn_vendor_split_collection(
  _payment_id uuid,
  _refund_reference text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _payment public.split_bill_participant_payments;
  _hold public.split_bill_settlement_holds;
  _original public.account_ledger;
  _settlement public.split_bill_settlements;
  _refund_ledger_id uuid;
  _remaining numeric(20,2);
BEGIN
  IF _refund_reference IS NULL OR length(btrim(_refund_reference)) < 8
     OR length(_refund_reference) > 200 THEN
    RAISE EXCEPTION 'A valid refund reference is required';
  END IF;

  SELECT * INTO _payment
  FROM public.split_bill_participant_payments WHERE id=_payment_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status','unknown_payment'); END IF;
  IF _payment.status='refunded' THEN
    RETURN jsonb_build_object('status','refunded','payment_id',_payment.id,'duplicate',true);
  END IF;
  IF _payment.status <> 'collected' OR _payment.ledger_id IS NULL THEN
    RAISE EXCEPTION 'Only a collected participant payment can be refunded';
  END IF;

  SELECT * INTO _settlement
  FROM public.split_bill_settlements WHERE bill_id=_payment.bill_id FOR UPDATE;
  IF NOT FOUND OR _settlement.status <> 'cancelled' OR _settlement.abort_reference IS NULL THEN
    RAISE EXCEPTION 'Settlement must be explicitly aborted before participant refunds';
  END IF;

  SELECT * INTO _hold
  FROM public.split_bill_settlement_holds WHERE payment_id=_payment.id FOR UPDATE;
  IF NOT FOUND OR _hold.status <> 'collected' THEN
    RAISE EXCEPTION 'Collected settlement hold not found';
  END IF;

  SELECT * INTO _original
  FROM public.account_ledger WHERE id=_payment.ledger_id FOR UPDATE;
  IF NOT FOUND OR _original.status <> 'completed'
     OR _original.kind <> 'withdrawal'
     OR _original.user_id <> _payment.user_id
     OR _original.account_id <> _hold.account_id
     OR _original.amount <> _payment.amount OR _original.currency <> 'NGN' THEN
    RAISE EXCEPTION 'Original collected wallet debit does not match';
  END IF;

  IF _settlement.collected_amount < _payment.amount THEN
    RAISE EXCEPTION 'Settlement collected balance is inconsistent';
  END IF;

  INSERT INTO public.account_ledger(
    user_id,account_id,kind,status,amount,currency,reference,provider,provider_ref
  ) VALUES (
    _payment.user_id,_hold.account_id,'transfer_in','completed',_payment.amount,'NGN',
    'Refund for NGN vendor Split Bill','fin3a_split_bill_refund',_refund_reference
  ) RETURNING id INTO _refund_ledger_id;

  INSERT INTO public.split_bill_settlement_ledger(
    settlement_id,bill_id,hold_id,entry_type,direction,amount,currency,
    idempotency_key,provider_reference
  ) VALUES (
    _settlement.id,_payment.bill_id,_hold.id,'participant_refund','debit',
    _payment.amount,'NGN','split-bill-refund:' || _payment.id::text,
    _refund_reference
  );

  UPDATE public.split_bill_settlement_holds
  SET status='refunded',refunded_at=now(),refund_ledger_id=_refund_ledger_id,updated_at=now()
  WHERE id=_hold.id AND status='collected';
  UPDATE public.split_bill_participant_payments
  SET status='refunded',updated_at=now()
  WHERE id=_payment.id AND status='collected';

  _remaining := _settlement.collected_amount - _payment.amount;
  UPDATE public.split_bill_settlements
  SET collected_amount=_remaining,
      status=CASE WHEN _settlement.status='cancelled' OR _remaining=0 THEN 'cancelled' ELSE 'funding' END,
      funded_at=NULL,updated_at=now()
  WHERE id=_settlement.id;

  IF _remaining=0 OR _settlement.status='cancelled' THEN
    UPDATE public.split_bills
    SET status='cancelled',settlement_status='cancelled',updated_at=now()
    WHERE id=_payment.bill_id;
  ELSE
    UPDATE public.split_bills
    SET settlement_status=CASE WHEN _settlement.status='cancelled' THEN 'cancelled' ELSE 'funding' END,
        status=CASE WHEN _settlement.status='cancelled' THEN 'cancelled' ELSE status END,
        updated_at=now()
    WHERE id=_payment.bill_id;
  END IF;

  RETURN jsonb_build_object('status','refunded','refund_ledger_id',_refund_ledger_id,
                            'remaining_collected',_remaining);
END;
$$;
REVOKE ALL ON FUNCTION public.refund_ngn_vendor_split_collection(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.refund_ngn_vendor_split_collection(uuid,text) TO service_role;


-- Read-only invariant report for QA and operations. No financial writes.
CREATE OR REPLACE FUNCTION public.audit_ngn_vendor_split_settlement(_bill_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _settlement public.split_bill_settlements;
  _journal_net numeric(20,2);
  _collected_holds numeric(20,2);
  _refunds numeric(20,2);
  _valid boolean;
BEGIN
  IF COALESCE(current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND NOT public.has_role(auth.uid(),'admin') THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO _settlement
  FROM public.split_bill_settlements WHERE bill_id=_bill_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('status','not_found'); END IF;

  SELECT COALESCE(sum(CASE WHEN direction='credit' THEN amount ELSE -amount END),0)
  INTO _journal_net
  FROM public.split_bill_settlement_ledger WHERE settlement_id=_settlement.id;
  SELECT COALESCE(sum(amount),0) INTO _collected_holds
  FROM public.split_bill_settlement_holds WHERE settlement_id=_settlement.id AND status='collected';
  SELECT COALESCE(sum(amount),0) INTO _refunds
  FROM public.split_bill_settlement_holds WHERE settlement_id=_settlement.id AND status='refunded';

  _valid := _journal_net=_settlement.collected_amount
    AND _collected_holds=_settlement.collected_amount
    AND _refunds=(SELECT COALESCE(sum(amount),0) FROM public.split_bill_settlement_ledger
                  WHERE settlement_id=_settlement.id AND entry_type='participant_refund')
    AND NOT EXISTS (
      SELECT 1 FROM public.split_bill_settlement_holds h
      JOIN public.account_ledger l ON l.id=h.wallet_ledger_id
      WHERE h.settlement_id=_settlement.id AND h.status IN ('collected','refunded')
        AND (l.status <> 'completed' OR l.kind <> 'withdrawal' OR l.amount <> h.amount
             OR l.user_id <> h.user_id OR l.account_id <> h.account_id OR l.currency <> 'NGN')
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.split_bill_settlement_holds h
      LEFT JOIN public.account_ledger r ON r.id=h.refund_ledger_id
      WHERE h.settlement_id=_settlement.id AND h.status='refunded'
        AND (r.id IS NULL OR r.status <> 'completed' OR r.kind <> 'transfer_in'
             OR r.amount <> h.amount OR r.user_id <> h.user_id OR r.account_id <> h.account_id)
    );

  RETURN jsonb_build_object(
    'status',CASE WHEN _valid THEN 'consistent' ELSE 'invariant_violation' END,
    'expected_amount',_settlement.expected_amount,
    'collected_amount',_settlement.collected_amount,
    'journal_net',_journal_net,
    'collected_holds',_collected_holds,
    'refunded_total',_refunds
  );
END;
$$;
REVOKE ALL ON FUNCTION public.audit_ngn_vendor_split_settlement(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.audit_ngn_vendor_split_settlement(uuid) TO service_role;


-- Explicit server-authorised abort. After this transition no payment retry or
-- vendor payout is possible; collected shares can only move through refunds.
CREATE OR REPLACE FUNCTION public.abort_ngn_vendor_split_settlement(
  _bill_id uuid,
  _abort_reference text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _bill public.split_bills;
  _settlement public.split_bill_settlements;
BEGIN
  IF _abort_reference IS NULL OR length(btrim(_abort_reference)) < 8
     OR length(_abort_reference) > 200 THEN
    RAISE EXCEPTION 'A valid abort reference is required';
  END IF;

  SELECT * INTO _bill FROM public.split_bills WHERE id=_bill_id FOR UPDATE;
  IF NOT FOUND OR _bill.settlement_mode <> 'ngn_vendor' THEN
    RETURN jsonb_build_object('status','unknown_vendor_bill');
  END IF;

  SELECT * INTO _settlement
  FROM public.split_bill_settlements WHERE bill_id=_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Settlement not found'; END IF;
  IF _settlement.status='cancelled' THEN
    RETURN jsonb_build_object('status','cancelled','duplicate',true,
                              'collected_amount',_settlement.collected_amount);
  END IF;
  IF _settlement.status IN ('payout_pending','payout_failed','completed') THEN
    RAISE EXCEPTION 'A payout-stage settlement cannot be aborted by this function';
  END IF;

  UPDATE public.split_bills
  SET status='cancelled',settlement_status='cancelled',updated_at=now()
  WHERE id=_bill_id;
  UPDATE public.split_bill_settlements
  SET status='cancelled',funded_at=NULL,abort_reference=_abort_reference,updated_at=now()
  WHERE id=_settlement.id;

  RETURN jsonb_build_object('status','cancelled',
                            'collected_amount_to_refund',_settlement.collected_amount,
                            'abort_reference',_abort_reference);
END;
$$;
REVOKE ALL ON FUNCTION public.abort_ngn_vendor_split_settlement(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.abort_ngn_vendor_split_settlement(uuid,text) TO service_role;


-- Replace abort with an atomic release of every still-pending reservation.
CREATE OR REPLACE FUNCTION public.abort_ngn_vendor_split_settlement(
  _bill_id uuid,
  _abort_reference text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _bill public.split_bills;
  _settlement public.split_bill_settlements;
  _released integer;
BEGIN
  IF _abort_reference IS NULL OR length(btrim(_abort_reference)) < 8
     OR length(_abort_reference) > 200 THEN
    RAISE EXCEPTION 'A valid abort reference is required';
  END IF;

  SELECT * INTO _bill FROM public.split_bills WHERE id=_bill_id FOR UPDATE;
  IF NOT FOUND OR _bill.settlement_mode <> 'ngn_vendor' THEN
    RETURN jsonb_build_object('status','unknown_vendor_bill');
  END IF;
  SELECT * INTO _settlement
  FROM public.split_bill_settlements WHERE bill_id=_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Settlement not found'; END IF;
  IF _settlement.status='cancelled' THEN
    RETURN jsonb_build_object('status','cancelled','duplicate',true,
                              'collected_amount',_settlement.collected_amount);
  END IF;
  IF _settlement.status IN ('payout_pending','payout_failed','completed') THEN
    RAISE EXCEPTION 'A payout-stage settlement cannot be aborted by this function';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.split_bill_settlement_holds h
    JOIN public.account_ledger l ON l.id=h.wallet_ledger_id
    WHERE h.settlement_id=_settlement.id AND h.status='reserved'
      AND l.status <> 'pending'
  ) THEN
    RAISE EXCEPTION 'A reservation is not pending; reconcile it before aborting';
  END IF;

  UPDATE public.account_ledger l
  SET status='failed',updated_at=now()
  FROM public.split_bill_settlement_holds h
  WHERE h.settlement_id=_settlement.id AND h.status='reserved'
    AND l.id=h.wallet_ledger_id AND l.status='pending';

  UPDATE public.split_bill_settlement_holds
  SET status='released',released_at=now(),updated_at=now()
  WHERE settlement_id=_settlement.id AND status='reserved';
  GET DIAGNOSTICS _released = ROW_COUNT;

  UPDATE public.split_bill_participant_payments p
  SET status='failed',updated_at=now()
  FROM public.split_bill_settlement_holds h
  WHERE h.settlement_id=_settlement.id AND h.payment_id=p.id
    AND h.status='released' AND p.status='reserved';

  UPDATE public.split_bills
  SET status='cancelled',settlement_status='cancelled',updated_at=now()
  WHERE id=_bill_id;
  UPDATE public.split_bill_settlements
  SET status='cancelled',funded_at=NULL,abort_reference=_abort_reference,updated_at=now()
  WHERE id=_settlement.id;

  RETURN jsonb_build_object('status','cancelled',
                            'released_reservations',_released,
                            'collected_amount_to_refund',_settlement.collected_amount,
                            'abort_reference',_abort_reference);
END;
$$;
REVOKE ALL ON FUNCTION public.abort_ngn_vendor_split_settlement(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.abort_ngn_vendor_split_settlement(uuid,text) TO service_role;
