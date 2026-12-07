-- Beneficiary registration atomicity and payment-gate contract.
-- Disposable PostgreSQL only; ciphertext is synthetic test data.
BEGIN;
DO $$
DECLARE
  creator uuid := '35000000-0000-4000-8000-000000000001';
  participant_user uuid := '35000000-0000-4000-8000-000000000002';
  bill uuid;
  participant uuid;
  v_account_id uuid;
  v_beneficiary_id uuid := '35000000-0000-4000-8000-000000000003';
  result jsonb;
  failed boolean := false;
BEGIN
  INSERT INTO public.split_bills(creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
  VALUES(creator,'QA beneficiary gate',25,'NGN','open','ngn_vendor','awaiting_payment')
  RETURNING id INTO bill;
  INSERT INTO public.split_bill_participants(bill_id,user_id,amount,acceptance_status,accepted_at)
  VALUES(bill,participant_user,25,'accepted',now()) RETURNING id INTO participant;
  INSERT INTO public.split_bill_settlements(bill_id,expected_amount,status)
  VALUES(bill,25,'awaiting_payment');
  INSERT INTO public.accounts(user_id,currency) VALUES(participant_user,'NGN') RETURNING id INTO v_account_id;
  INSERT INTO public.account_ledger(user_id,account_id,kind,status,amount,currency,provider,provider_ref)
  VALUES(participant_user,v_account_id,'deposit','completed',100,'NGN','qa','qa-beneficiary-gate-funds');

  PERFORM set_config('request.jwt.claim.sub',participant_user::text,true);
  BEGIN
    PERFORM public.authorize_ngn_vendor_split_payment(participant,'qa-beneficiary-missing-payment-key');
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%verified vendor bank beneficiary is required%' THEN RAISE; END IF;
    failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Payment was authorised without a verified beneficiary'; END IF;
  IF EXISTS(SELECT 1 FROM public.split_bill_participant_payments WHERE bill_id=bill)
     OR EXISTS(SELECT 1 FROM public.account_ledger WHERE account_id=v_account_id AND kind='withdrawal') THEN
    RAISE EXCEPTION 'Missing beneficiary created a payment or wallet reservation';
  END IF;

  PERFORM set_config('request.jwt.claim.role','service_role',true);
  result := public.register_ngn_vendor_split_beneficiary(
    bill,v_beneficiary_id,creator,'044','Access Bank','QA Vendor','1234',
    decode(repeat('00',38),'hex'),'v1',now()
  );
  IF result->>'status'<>'registered' THEN RAISE EXCEPTION 'Atomic beneficiary registration failed: %',result; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.split_bill_vendor_beneficiaries b
    JOIN public.split_bill_vendor_bank_secrets s ON s.beneficiary_id=b.id
    WHERE b.id=v_beneficiary_id AND b.bill_id=bill
      AND b.verification_status='verified'
      AND octet_length(s.account_number_ciphertext)=38
  ) THEN RAISE EXCEPTION 'Beneficiary metadata and encrypted secret were not both persisted'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.split_bill_settlements
    WHERE bill_id=bill AND vendor_beneficiary_id=v_beneficiary_id
  ) THEN RAISE EXCEPTION 'Settlement was not bound to the registered beneficiary'; END IF;

  failed := false;
  BEGIN
    UPDATE public.split_bill_vendor_beneficiaries
    SET account_name='Substituted Vendor' WHERE id=v_beneficiary_id;
  EXCEPTION WHEN raise_exception THEN
    failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Registered vendor beneficiary metadata was mutable'; END IF;

  failed := false;
  BEGIN
    DELETE FROM public.split_bill_vendor_beneficiaries WHERE id=v_beneficiary_id;
  EXCEPTION WHEN raise_exception THEN
    failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Registered vendor beneficiary could be deleted'; END IF;

  failed := false;
  BEGIN
    UPDATE public.split_bill_settlements
    SET vendor_beneficiary_id='35000000-0000-4000-8000-000000000099'
    WHERE bill_id=bill;
  EXCEPTION WHEN raise_exception THEN
    failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Settlement beneficiary snapshot could be rebound'; END IF;

  PERFORM set_config('request.jwt.claim.role','',true);
  PERFORM set_config('request.jwt.claim.sub',participant_user::text,true);
  result := public.authorize_ngn_vendor_split_payment(participant,'qa-beneficiary-valid-payment-key');
  IF result->>'status'<>'reserved' THEN RAISE EXCEPTION 'Verified beneficiary did not unlock explicit payment: %',result; END IF;
END $$;
ROLLBACK;
