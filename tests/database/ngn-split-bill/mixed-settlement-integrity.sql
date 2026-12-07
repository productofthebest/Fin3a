-- Mixed participant collection, retry, abort and refund integrity tests.
-- Runs only against the disposable PostgreSQL integration database.
BEGIN;
DO $$
DECLARE
  creator uuid := '34000000-0000-4000-8000-000000000001';
  user_a uuid := '34000000-0000-4000-8000-000000000002';
  user_b uuid := '34000000-0000-4000-8000-000000000003';
  bill uuid;
  pa uuid;
  pb uuid;
  acct_a uuid;
  acct_b uuid;
  beneficiary uuid;
  pay_a uuid;
  pay_b uuid;
  r jsonb;
  audit_status text;
BEGIN
  -- Scenario 1: one share is collected, the other fails, then explicitly
  -- retries and collects. The first collection must remain intact throughout.
  INSERT INTO public.split_bills
    (creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
  VALUES
    (creator,'QA mixed collection and retry',100,'NGN','open','ngn_vendor','awaiting_payment')
  RETURNING id INTO bill;
  INSERT INTO public.split_bill_participants
    (bill_id,user_id,amount,acceptance_status,accepted_at)
  VALUES (bill,user_a,50,'accepted',now()) RETURNING id INTO pa;
  INSERT INTO public.split_bill_participants
    (bill_id,user_id,amount,acceptance_status,accepted_at)
  VALUES (bill,user_b,50,'accepted',now()) RETURNING id INTO pb;
  INSERT INTO public.split_bill_settlements(bill_id,expected_amount,status)
  VALUES (bill,100,'awaiting_payment');
  INSERT INTO public.split_bill_vendor_beneficiaries(bill_id,created_by,bank_code,bank_name,account_name,account_number_last4,verification_status,verified_at)
  VALUES (bill,creator,'044','Access Bank','QA Vendor','1234','verified',now()) RETURNING id INTO beneficiary;
  INSERT INTO public.split_bill_vendor_bank_secrets(beneficiary_id,account_number_ciphertext,encryption_key_version)
  VALUES (beneficiary,decode(repeat('00',38),'hex'),'v1');
  INSERT INTO public.accounts(user_id,currency) VALUES(user_a,'NGN') RETURNING id INTO acct_a;
  INSERT INTO public.accounts(user_id,currency) VALUES(user_b,'NGN') RETURNING id INTO acct_b;
  INSERT INTO public.account_ledger(user_id,account_id,kind,status,amount,currency,provider,provider_ref)
  VALUES
    (user_a,acct_a,'deposit','completed',100,'NGN','qa','qa-mixed-retry-deposit-a'),
    (user_b,acct_b,'deposit','completed',100,'NGN','qa','qa-mixed-retry-deposit-b');

  PERFORM set_config('request.jwt.claim.sub',user_a::text,true);
  r:=public.authorize_ngn_vendor_split_payment(pa,'qa-mixed-retry-a-payment-key');
  IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Participant A reservation failed: %',r; END IF;
  pay_a:=(r->>'payment_id')::uuid;
  PERFORM set_config('request.jwt.claim.role','service_role',true);
  r:=public.confirm_ngn_vendor_split_collection(pay_a,'qa-mixed-retry-a-collect-01');
  IF r->>'status'<>'collected' THEN RAISE EXCEPTION 'Participant A collection failed: %',r; END IF;

  PERFORM set_config('request.jwt.claim.sub',user_b::text,true);
  r:=public.authorize_ngn_vendor_split_payment(pb,'qa-mixed-retry-b-payment-key');
  IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Participant B reservation failed: %',r; END IF;
  pay_b:=(r->>'payment_id')::uuid;
  PERFORM set_config('request.jwt.claim.role','service_role',true);
  r:=public.release_failed_ngn_vendor_split_reservation(pay_b,'qa-mixed-retry-b-failure-01');
  IF r->>'status'<>'released' THEN RAISE EXCEPTION 'Participant B failure release failed: %',r; END IF;

  IF (SELECT collected_amount FROM public.split_bill_settlements WHERE bill_id=bill)<>50
     OR (SELECT status FROM public.split_bill_settlements WHERE bill_id=bill)<>'funding'
     OR (SELECT status FROM public.split_bills WHERE id=bill)<>'open' THEN
    RAISE EXCEPTION 'A failed share incorrectly changed or cancelled the already-funded partial settlement';
  END IF;
  IF (SELECT status FROM public.split_bill_participant_payments WHERE id=pay_a)<>'collected'
     OR (SELECT status FROM public.split_bill_settlement_holds WHERE payment_id=pay_a)<>'collected' THEN
    RAISE EXCEPTION 'Participant A collected funds were not preserved after B failed';
  END IF;

  PERFORM set_config('request.jwt.claim.sub',user_b::text,true);
  r:=public.authorize_ngn_vendor_split_payment(pb,'qa-mixed-retry-b-payment-key-02');
  IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Participant B retry failed: %',r; END IF;
  pay_b:=(r->>'payment_id')::uuid;
  PERFORM set_config('request.jwt.claim.role','service_role',true);
  r:=public.confirm_ngn_vendor_split_collection(pay_b,'qa-mixed-retry-b-collect-02');
  IF r->>'status'<>'fully_funded' THEN RAISE EXCEPTION 'Retry collection did not fully fund settlement: %',r; END IF;
  IF (SELECT collected_amount FROM public.split_bill_settlements WHERE bill_id=bill)<>100
     OR (SELECT status FROM public.split_bill_settlements WHERE bill_id=bill)<>'funded'
     OR (SELECT settlement_status FROM public.split_bills WHERE id=bill)<>'funded' THEN
    RAISE EXCEPTION 'Settlement did not reach fully funded state after retry';
  END IF;
  audit_status:=public.audit_ngn_vendor_split_settlement(bill)->>'status';
  IF audit_status<>'consistent' THEN RAISE EXCEPTION 'Mixed retry audit failed: %',audit_status; END IF;

  -- Scenario 2: abort with one collected share and one pending reservation.
  -- Abort must atomically release the pending share; the collected share must
  -- remain visible until separately refunded exactly once.
  INSERT INTO public.split_bills
    (creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
  VALUES
    (creator,'QA mixed abort and refund',100,'NGN','open','ngn_vendor','awaiting_payment')
  RETURNING id INTO bill;
  INSERT INTO public.split_bill_participants
    (bill_id,user_id,amount,acceptance_status,accepted_at)
  VALUES (bill,user_a,50,'accepted',now()) RETURNING id INTO pa;
  INSERT INTO public.split_bill_participants
    (bill_id,user_id,amount,acceptance_status,accepted_at)
  VALUES (bill,user_b,50,'accepted',now()) RETURNING id INTO pb;
  INSERT INTO public.split_bill_settlements(bill_id,expected_amount,status)
  VALUES (bill,100,'awaiting_payment');
  INSERT INTO public.split_bill_vendor_beneficiaries(bill_id,created_by,bank_code,bank_name,account_name,account_number_last4,verification_status,verified_at)
  VALUES (bill,creator,'044','Access Bank','QA Vendor','1234','verified',now()) RETURNING id INTO beneficiary;
  INSERT INTO public.split_bill_vendor_bank_secrets(beneficiary_id,account_number_ciphertext,encryption_key_version)
  VALUES (beneficiary,decode(repeat('00',38),'hex'),'v1');

  PERFORM set_config('request.jwt.claim.sub',user_a::text,true);
  r:=public.authorize_ngn_vendor_split_payment(pa,'qa-mixed-abort-a-payment-key');
  IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Abort scenario A reservation failed: %',r; END IF;
  pay_a:=(r->>'payment_id')::uuid;
  PERFORM set_config('request.jwt.claim.role','service_role',true);
  r:=public.confirm_ngn_vendor_split_collection(pay_a,'qa-mixed-abort-a-collect-01');
  IF r->>'status'<>'collected' THEN RAISE EXCEPTION 'Abort scenario A collection failed: %',r; END IF;

  PERFORM set_config('request.jwt.claim.sub',user_b::text,true);
  r:=public.authorize_ngn_vendor_split_payment(pb,'qa-mixed-abort-b-payment-key');
  IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Abort scenario B reservation failed: %',r; END IF;
  pay_b:=(r->>'payment_id')::uuid;

  PERFORM set_config('request.jwt.claim.role','service_role',true);
  r:=public.abort_ngn_vendor_split_settlement(bill,'qa-mixed-abort-reference-01');
  IF r->>'status'<>'cancelled' OR (r->>'released_reservations')::integer<>1 THEN
    RAISE EXCEPTION 'Abort did not cancel and release exactly one pending reservation: %',r;
  END IF;
  IF (SELECT status FROM public.split_bill_participant_payments WHERE id=pay_b)<>'failed'
     OR (SELECT status FROM public.split_bill_settlement_holds WHERE payment_id=pay_b)<>'released'
     OR (SELECT status FROM public.account_ledger WHERE id=(SELECT ledger_id FROM public.split_bill_participant_payments WHERE id=pay_b))<>'failed' THEN
    RAISE EXCEPTION 'Abort left a pending participant reservation stranded';
  END IF;
  IF (SELECT status FROM public.split_bill_participant_payments WHERE id=pay_a)<>'collected'
     OR (SELECT collected_amount FROM public.split_bill_settlements WHERE bill_id=bill)<>50 THEN
    RAISE EXCEPTION 'Abort incorrectly erased or released collected participant funds';
  END IF;

  r:=public.refund_ngn_vendor_split_collection(pay_a,'qa-mixed-abort-a-refund-01');
  IF r->>'status'<>'refunded' OR (r->>'remaining_collected')::numeric<>0 THEN
    RAISE EXCEPTION 'Collected share refund failed after abort: %',r;
  END IF;
  r:=public.refund_ngn_vendor_split_collection(pay_a,'qa-mixed-abort-a-refund-01');
  IF r->>'status'<>'refunded' OR r->>'duplicate'<>'true' THEN
    RAISE EXCEPTION 'Duplicate collected-share refund was not idempotent: %',r;
  END IF;
  IF (SELECT count(*) FROM public.account_ledger
      WHERE account_id=acct_a AND provider='fin3a_split_bill_refund'
        AND provider_ref='qa-mixed-abort-a-refund-01')<>1 THEN
    RAISE EXCEPTION 'Abort/refund flow credited participant A more than once';
  END IF;
  IF (SELECT count(*) FROM public.split_bill_settlement_ledger
      WHERE bill_id=bill AND entry_type='participant_refund')<>1 THEN
    RAISE EXCEPTION 'Abort/refund flow wrote an incorrect refund journal count';
  END IF;
  audit_status:=public.audit_ngn_vendor_split_settlement(bill)->>'status';
  IF audit_status<>'consistent' THEN RAISE EXCEPTION 'Abort/refund audit failed: %',audit_status; END IF;
END $$;
ROLLBACK;
