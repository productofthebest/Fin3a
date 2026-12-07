-- Atomic verified NGN vendor beneficiary persistence and payment gate.
-- This migration does not create or initiate vendor payouts.

CREATE OR REPLACE FUNCTION public.register_ngn_vendor_split_beneficiary(
  _bill_id uuid,
  _beneficiary_id uuid,
  _created_by uuid,
  _bank_code text,
  _bank_name text,
  _account_name text,
  _account_number_last4 text,
  _ciphertext bytea,
  _key_version text,
  _verified_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _bill public.split_bills;
BEGIN
  IF auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'Service role required';
  END IF;
  IF _bill_id IS NULL OR _beneficiary_id IS NULL OR _created_by IS NULL
     OR _bank_code IS NULL OR _bank_code !~ '^[A-Za-z0-9_-]{1,32}$'
     OR _bank_name IS NULL OR length(btrim(_bank_name)) NOT BETWEEN 1 AND 120
     OR _account_name IS NULL OR length(btrim(_account_name)) NOT BETWEEN 1 AND 160
     OR _account_number_last4 IS NULL OR _account_number_last4 !~ '^[0-9]{4}$'
     OR _ciphertext IS NULL OR octet_length(_ciphertext) <> 38
     OR _key_version IS NULL OR _key_version !~ '^v[1-9][0-9]{0,3}$'
     OR _verified_at IS NULL OR _verified_at > now() + interval '1 minute' THEN
    RAISE EXCEPTION 'Invalid verified beneficiary record';
  END IF;

  SELECT * INTO _bill FROM public.split_bills
  WHERE id=_bill_id FOR UPDATE;
  IF NOT FOUND OR _bill.creator_id <> _created_by
     OR _bill.settlement_mode <> 'ngn_vendor' OR _bill.currency <> 'NGN'
     OR _bill.status <> 'open'
     OR _bill.settlement_status NOT IN ('awaiting_acceptance','awaiting_payment') THEN
    RAISE EXCEPTION 'Bill is not eligible for beneficiary registration';
  END IF;

  INSERT INTO public.split_bill_vendor_beneficiaries(
    id,bill_id,created_by,country_code,currency,bank_code,bank_name,
    account_name,account_number_last4,verification_status,verified_at
  ) VALUES (
    _beneficiary_id,_bill_id,_created_by,'NG','NGN',_bank_code,btrim(_bank_name),
    btrim(_account_name),_account_number_last4,'verified',_verified_at
  );

  INSERT INTO public.split_bill_vendor_bank_secrets(
    beneficiary_id,account_number_ciphertext,encryption_key_version
  ) VALUES (_beneficiary_id,_ciphertext,_key_version);

  RETURN jsonb_build_object('status','registered','beneficiary_id',_beneficiary_id);
END;
$$;

REVOKE ALL ON FUNCTION public.register_ngn_vendor_split_beneficiary(uuid,uuid,uuid,text,text,text,text,bytea,text,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.register_ngn_vendor_split_beneficiary(uuid,uuid,uuid,text,text,text,text,bytea,text,timestamptz) TO service_role;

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

  IF NOT EXISTS (
    SELECT 1
    FROM public.split_bill_vendor_beneficiaries b
    JOIN public.split_bill_vendor_bank_secrets s ON s.beneficiary_id=b.id
    WHERE b.bill_id=_bill.id AND b.created_by=_bill.creator_id
      AND b.country_code='NG' AND b.currency='NGN'
      AND b.verification_status='verified' AND b.verified_at IS NOT NULL
      AND octet_length(s.account_number_ciphertext)=38
      AND s.encryption_key_version ~ '^v[1-9][0-9]{0,3}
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

  ) THEN
    RAISE EXCEPTION 'A verified vendor bank beneficiary is required before payment';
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
