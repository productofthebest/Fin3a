-- Isolated contract tests for NGN vendor payout preparation and guarded finalization.
-- This file runs only against the disposable PostgreSQL service in CI.
\set ON_ERROR_STOP on
BEGIN;

DO $$
DECLARE
  v_result jsonb;
  v_id uuid;
  v_ref text;
BEGIN
  INSERT INTO auth.users(id,email) VALUES
    ('59000000-0000-4000-8000-000000000002','qa-payout-creator@example.invalid'),
    ('59000000-0000-4000-8000-000000000004','qa-payout-participant@example.invalid');

  INSERT INTO public.split_bills
    (id,creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
  VALUES
    ('59000000-0000-4000-8000-000000000001',
     '59000000-0000-4000-8000-000000000002',
     'QA payout preparation',100,'NGN','open','ngn_vendor','funded');

  INSERT INTO public.split_bill_participants
    (id,bill_id,user_id,amount,acceptance_status,accepted_at,payment_authorized_at)
  VALUES
    ('59000000-0000-4000-8000-000000000003',
     '59000000-0000-4000-8000-000000000001',
     '59000000-0000-4000-8000-000000000004',
     100,'accepted',now(),now());

  INSERT INTO public.split_bill_settlements
    (id,bill_id,expected_amount,collected_amount,status,funded_at)
  VALUES
    ('59000000-0000-4000-8000-000000000005',
     '59000000-0000-4000-8000-000000000001',100,100,'funded',now());

  INSERT INTO public.split_bill_vendor_beneficiaries
    (id,bill_id,created_by,bank_code,bank_name,account_name,account_number_last4,verification_status,verified_at)
  VALUES
    ('59000000-0000-4000-8000-000000000006',
     '59000000-0000-4000-8000-000000000001',
     '59000000-0000-4000-8000-000000000002',
     '044','Access Bank','QA Vendor','1234','verified',now());

  INSERT INTO public.split_bill_vendor_bank_secrets
    (beneficiary_id,account_number_ciphertext,encryption_key_version)
  VALUES
    ('59000000-0000-4000-8000-000000000006',decode(repeat('ab',38),'hex'),'v1');

  INSERT INTO public.accounts(id,user_id,currency)
  VALUES ('59000000-0000-4000-8000-000000000007',
          '59000000-0000-4000-8000-000000000004','NGN');

  INSERT INTO public.account_ledger
    (id,user_id,account_id,kind,status,amount,currency,provider,provider_ref)
  VALUES
    ('59000000-0000-4000-8000-000000000008',
     '59000000-0000-4000-8000-000000000004',
     '59000000-0000-4000-8000-000000000007',
     'withdrawal','completed',100,'NGN','fin3a_split_bill_hold','qa-payout-wallet-debit');

  INSERT INTO public.split_bill_participant_payments
    (id,bill_id,participant_id,user_id,amount,idempotency_key,status,ledger_id,authorised_at,collected_at)
  VALUES
    ('59000000-0000-4000-8000-000000000009',
     '59000000-0000-4000-8000-000000000001',
     '59000000-0000-4000-8000-000000000003',
     '59000000-0000-4000-8000-000000000004',
     100,'qa-payout-payment-idempotency-01','collected',
     '59000000-0000-4000-8000-000000000008',now(),now());

  INSERT INTO public.split_bill_settlement_holds
    (id,settlement_id,bill_id,participant_id,payment_id,user_id,account_id,wallet_ledger_id,amount,currency,status,collected_at)
  VALUES
    ('59000000-0000-4000-8000-000000000010',
     '59000000-0000-4000-8000-000000000005',
     '59000000-0000-4000-8000-000000000001',
     '59000000-0000-4000-8000-000000000003',
     '59000000-0000-4000-8000-000000000009',
     '59000000-0000-4000-8000-000000000004',
     '59000000-0000-4000-8000-000000000007',
     '59000000-0000-4000-8000-000000000008',
     100,'NGN','collected',now());

  INSERT INTO public.split_bill_settlement_ledger
    (settlement_id,bill_id,hold_id,entry_type,direction,amount,currency,idempotency_key,provider_reference)
  VALUES
    ('59000000-0000-4000-8000-000000000005',
     '59000000-0000-4000-8000-000000000001',
     '59000000-0000-4000-8000-000000000010',
     'participant_collection','credit',100,'NGN',
     'qa-payout-collection-journal-01','qa-payout-collection-ref-01');

  PERFORM set_config('request.jwt.claim.role','service_role',true);
  -- Incomplete collection is rejected even if an upstream status is forged.
  UPDATE public.split_bill_participant_payments SET status='failed',collected_at=NULL
  WHERE id='59000000-0000-4000-8000-000000000009';
  BEGIN
    PERFORM public.prepare_ngn_vendor_split_payout(
      '59000000-0000-4000-8000-000000000001',
      'F3SV-59000000000040008000000000000005',
      'qa-payout-preparation-idempotency-04',
      '59000000-0000-4000-8000-000000000002'
    );
    RAISE EXCEPTION 'Incomplete payment unexpectedly passed preparation';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='Incomplete payment unexpectedly passed preparation' THEN RAISE; END IF;
  END;
  UPDATE public.split_bill_participant_payments
  SET status='collected',collected_at=now()
  WHERE id='59000000-0000-4000-8000-000000000009';
  v_result := public.prepare_ngn_vendor_split_payout(
    '59000000-0000-4000-8000-000000000001',
    'F3SV-59000000000040008000000000000001',
    'qa-payout-preparation-idempotency-01',
    '59000000-0000-4000-8000-000000000002'
  );
  IF v_result->>'status'<>'prepared' THEN
    RAISE EXCEPTION 'Expected prepared status, got %',v_result;
  END IF;
  v_id := (v_result->>'preparation_id')::uuid;
  v_ref := v_result->>'payout_reference';

  -- Same key and different key both resolve to the one immutable preparation.
  v_result := public.prepare_ngn_vendor_split_payout(
    '59000000-0000-4000-8000-000000000001',
    'F3SV-59000000000040008000000000000002',
    'qa-payout-preparation-idempotency-01',
    '59000000-0000-4000-8000-000000000002'
  );
  IF v_result->>'status'<>'prepared'
     OR (v_result->>'preparation_id')::uuid<>v_id
     OR v_result->>'payout_reference'<>v_ref
     OR v_result->>'duplicate'<>'true' THEN
    RAISE EXCEPTION 'Same-key retry did not return the original preparation: %',v_result;
  END IF;

  v_result := public.prepare_ngn_vendor_split_payout(
    '59000000-0000-4000-8000-000000000001',
    'F3SV-59000000000040008000000000000003',
    'qa-payout-preparation-idempotency-02',
    '59000000-0000-4000-8000-000000000002'
  );
  IF v_result->>'status'<>'already_prepared'
     OR (v_result->>'preparation_id')::uuid<>v_id THEN
    RAISE EXCEPTION 'Different-key retry did not resolve to the existing preparation: %',v_result;
  END IF;

  IF (SELECT count(*) FROM public.split_bill_vendor_payout_preparations
      WHERE settlement_id='59000000-0000-4000-8000-000000000005')<>1 THEN
    RAISE EXCEPTION 'More than one payout preparation exists for the settlement';
  END IF;
  IF (SELECT status FROM public.split_bill_settlements
      WHERE id='59000000-0000-4000-8000-000000000005')<>'funded'
     OR (SELECT settlement_status FROM public.split_bills
         WHERE id='59000000-0000-4000-8000-000000000001')<>'funded' THEN
    RAISE EXCEPTION 'Preparation must not change settlement or bill to submitted/completed';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.split_bill_vendor_payout_preparations
    WHERE id=v_id AND (status<>'prepared' OR amount<>100 OR currency<>'NGN'
      OR account_number_last4<>'1234' OR beneficiary_id<>'59000000-0000-4000-8000-000000000006')
  ) THEN
    RAISE EXCEPTION 'Prepared record does not match the immutable beneficiary snapshot';
  END IF;

  -- Preparation snapshots cannot be edited or deleted, including by service_role.
  BEGIN
    UPDATE public.split_bill_vendor_payout_preparations
    SET amount=101 WHERE id=v_id;
    RAISE EXCEPTION 'Payout preparation update unexpectedly succeeded';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='Payout preparation update unexpectedly succeeded' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%immutable%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM public.split_bill_vendor_payout_preparations WHERE id=v_id;
    RAISE EXCEPTION 'Payout preparation delete unexpectedly succeeded';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='Payout preparation delete unexpectedly succeeded' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%immutable%' THEN RAISE; END IF;
  END;
  IF (SELECT count(*) FROM public.split_bill_vendor_payout_preparations WHERE id=v_id)<>1 THEN
    RAISE EXCEPTION 'Immutable payout preparation record was changed or deleted';
  END IF;
  BEGIN
    TRUNCATE public.split_bill_vendor_payout_preparations CASCADE;
    RAISE EXCEPTION 'Payout preparation truncate unexpectedly succeeded';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='Payout preparation truncate unexpectedly succeeded' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%immutable%' THEN RAISE; END IF;
  END;
  IF (SELECT count(*) FROM public.split_bill_vendor_payout_preparations WHERE id=v_id)<>1 THEN
    RAISE EXCEPTION 'Truncate unexpectedly removed immutable payout preparation';
  END IF;


  -- A non-creator cannot prepare, even with the service role.
  BEGIN
    PERFORM public.prepare_ngn_vendor_split_payout(
      '59000000-0000-4000-8000-000000000001',
      'F3SV-59000000000040008000000000000004',
      'qa-payout-preparation-idempotency-03',
      '59000000-0000-4000-8000-000000000004'
    );
    RAISE EXCEPTION 'Non-creator unexpectedly prepared a payout';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='Non-creator unexpectedly prepared a payout' THEN RAISE; END IF;
  END;


  IF has_table_privilege('service_role','public.split_bill_vendor_payout_preparations','INSERT')
     OR has_table_privilege('service_role','public.split_bill_vendor_payout_preparations','UPDATE')
     OR has_table_privilege('service_role','public.split_bill_vendor_payout_preparations','DELETE')
     OR has_table_privilege('service_role','public.split_bill_vendor_payout_preparations','TRUNCATE') THEN
    RAISE EXCEPTION 'Service role must read payout preparations but cannot mutate or truncate immutable snapshots';
  END IF;
  IF NOT has_table_privilege('service_role','public.split_bill_vendor_payout_preparations','SELECT') THEN
    RAISE EXCEPTION 'Service role must retain read access to payout preparations';
  END IF;

  IF has_table_privilege('service_role','public.split_bill_vendor_payout_attempts','INSERT')
     OR has_table_privilege('service_role','public.split_bill_vendor_payout_attempts','UPDATE')
     OR has_table_privilege('service_role','public.split_bill_vendor_payout_attempts','DELETE') THEN
    RAISE EXCEPTION 'Service role must write payout attempts only through guarded database functions';
  END IF;

  -- A separate payout attempt is created without changing immutable preparation or settlement.
  v_result := public.create_ngn_vendor_payout_attempt(
    v_id,'F3SV-59000000000040008000000000000011',
    'qa-payout-attempt-idempotency-01'
  );
  IF v_result->>'status'<>'created' THEN
    RAISE EXCEPTION 'Expected a new queued attempt, got %',v_result;
  END IF;
  DECLARE
    v_attempt_id uuid := (v_result->>'attempt_id')::uuid;
  BEGIN
    v_result := public.create_ngn_vendor_payout_attempt(
      v_id,'F3SV-59000000000040008000000000000012',
      'qa-payout-attempt-idempotency-01'
    );
    IF v_result->>'status'<>'existing'
       OR (v_result->>'attempt_id')::uuid<>v_attempt_id THEN
      RAISE EXCEPTION 'Idempotent attempt request did not return original attempt';
    END IF;

    v_result := public.create_ngn_vendor_payout_attempt(
      v_id,'F3SV-59000000000040008000000000000013',
      'qa-payout-attempt-idempotency-02'
    );
    IF v_result->>'status'<>'attempt_exists'
       OR (v_result->>'attempt_id')::uuid<>v_attempt_id THEN
      RAISE EXCEPTION 'A second active attempt was not blocked';
    END IF;
    IF (SELECT count(*) FROM public.split_bill_vendor_payout_attempts
        WHERE preparation_id=v_id AND status IN ('queued','submitting','pending','unknown'))<>1 THEN
      RAISE EXCEPTION 'More than one active payout attempt exists';
    END IF;
    IF (SELECT status FROM public.split_bill_settlements
        WHERE id='59000000-0000-4000-8000-000000000005')<>'funded' THEN
      RAISE EXCEPTION 'Queued attempt must not change settlement status';
    END IF;

    PERFORM public.transition_ngn_vendor_payout_attempt(v_attempt_id,'submitting');
    BEGIN
      PERFORM public.transition_ngn_vendor_payout_attempt(
        v_attempt_id,'successful','F3SV-59000000000040008000000000000011',
        'NGN',99,'qa-transfer-incorrect'
      );
      RAISE EXCEPTION 'Mismatched amount unexpectedly succeeded';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Mismatched amount unexpectedly succeeded' THEN RAISE; END IF;
    END;
    PERFORM public.transition_ngn_vendor_payout_attempt(v_attempt_id,'failed',NULL,NULL,NULL,NULL,'PROVIDER_REJECTED');
    BEGIN
      PERFORM public.finalize_ngn_vendor_split_settlement(
        '59000000-0000-4000-8000-000000000005',v_attempt_id
      );
      RAISE EXCEPTION 'Failed attempt unexpectedly finalized settlement';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Failed attempt unexpectedly finalized settlement' THEN RAISE; END IF;
    END;

    -- A fresh attempt is permitted only after the prior attempt is definitively failed.
    v_result := public.create_ngn_vendor_payout_attempt(
      v_id,'F3SV-59000000000040008000000000000014',
      'qa-payout-attempt-idempotency-03'
    );
    IF v_result->>'status'<>'created' THEN
      RAISE EXCEPTION 'A new attempt after definitive failure was not created: %',v_result;
    END IF;
    v_attempt_id := (v_result->>'attempt_id')::uuid;
    PERFORM public.transition_ngn_vendor_payout_attempt(v_attempt_id,'submitting');

    BEGIN
      PERFORM public.transition_ngn_vendor_payout_attempt(
        v_attempt_id,'successful','F3SV-WRONG-PROVIDER-REFERENCE',
        'NGN',100,'qa-transfer-wrong-reference'
      );
      RAISE EXCEPTION 'Incorrect provider reference unexpectedly succeeded';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Incorrect provider reference unexpectedly succeeded' THEN RAISE; END IF;
    END;
    BEGIN
      PERFORM public.transition_ngn_vendor_payout_attempt(
        v_attempt_id,'successful','F3SV-59000000000040008000000000000014',
        'USD',100,'qa-transfer-wrong-currency'
      );
      RAISE EXCEPTION 'Incorrect payout currency unexpectedly succeeded';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Incorrect payout currency unexpectedly succeeded' THEN RAISE; END IF;
    END;

    PERFORM public.transition_ngn_vendor_payout_attempt(v_attempt_id,'unknown',NULL,NULL,NULL,NULL,'TIMEOUT');
    BEGIN
      PERFORM public.finalize_ngn_vendor_split_settlement(
        '59000000-0000-4000-8000-000000000005',v_attempt_id
      );
      RAISE EXCEPTION 'Unknown attempt unexpectedly finalized settlement';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Unknown attempt unexpectedly finalized settlement' THEN RAISE; END IF;
    END;
    BEGIN
      PERFORM public.transition_ngn_vendor_payout_attempt(v_attempt_id,'submitting');
      RAISE EXCEPTION 'Unknown attempt unexpectedly retried without reconciliation';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Unknown attempt unexpectedly retried without reconciliation' THEN RAISE; END IF;
    END;
    PERFORM public.transition_ngn_vendor_payout_attempt(
      v_attempt_id,'pending',NULL,NULL,NULL,NULL,NULL,true
    );
    BEGIN
      PERFORM public.finalize_ngn_vendor_split_settlement(
        '59000000-0000-4000-8000-000000000005',v_attempt_id
      );
      RAISE EXCEPTION 'Pending attempt unexpectedly finalized settlement';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Pending attempt unexpectedly finalized settlement' THEN RAISE; END IF;
    END;
    PERFORM public.transition_ngn_vendor_payout_attempt(
      v_attempt_id,'successful','F3SV-59000000000040008000000000000014',
      'NGN',100,'qa-transfer-verified',NULL,true
    );
    IF (SELECT status FROM public.split_bill_vendor_payout_attempts WHERE id=v_attempt_id)<>'successful' THEN
      RAISE EXCEPTION 'Verified successful attempt was not recorded';
    END IF;
    IF (SELECT status FROM public.split_bill_settlements
        WHERE id='59000000-0000-4000-8000-000000000005')<>'funded'
       OR (SELECT settlement_status FROM public.split_bills
           WHERE id='59000000-0000-4000-8000-000000000001')<>'funded' THEN
      RAISE EXCEPTION 'Successful attempt must not finalize settlement until guarded finalization is invoked';
    END IF;
    -- A successful attempt cannot be reused against a different settlement.
    INSERT INTO public.split_bills
      (id,creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
    VALUES
      ('59100000-0000-4000-8000-000000000001',
       '59000000-0000-4000-8000-000000000002',
       'QA unrelated funded settlement',100,'NGN','open','ngn_vendor','funded');
    INSERT INTO public.split_bill_settlements
      (id,bill_id,expected_amount,collected_amount,status,funded_at)
    VALUES
      ('59100000-0000-4000-8000-000000000005',
       '59100000-0000-4000-8000-000000000001',100,100,'funded',now());
    BEGIN
      PERFORM public.finalize_ngn_vendor_split_settlement(
        '59100000-0000-4000-8000-000000000005',v_attempt_id
      );
      RAISE EXCEPTION 'Attempt unexpectedly finalized an unrelated settlement';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Attempt unexpectedly finalized an unrelated settlement' THEN RAISE; END IF;
    END;
    IF (SELECT status FROM public.split_bill_settlements
        WHERE id='59100000-0000-4000-8000-000000000005')<>'funded' THEN
      RAISE EXCEPTION 'Mismatched settlement was changed by finalization';
    END IF;

    -- Direct service-role table writes must not bypass the finalizer.
    BEGIN
      UPDATE public.split_bill_settlements
      SET status='completed',completed_at=now()
      WHERE id='59000000-0000-4000-8000-000000000005';
      RAISE EXCEPTION 'Direct settlement completion unexpectedly succeeded';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Direct settlement completion unexpectedly succeeded' THEN RAISE; END IF;
      IF SQLERRM NOT LIKE '%guarded database finalization%' THEN RAISE; END IF;
    END;
    BEGIN
      UPDATE public.split_bills
      SET settlement_status='completed'
      WHERE id='59000000-0000-4000-8000-000000000001';
      RAISE EXCEPTION 'Direct bill completion unexpectedly succeeded';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Direct bill completion unexpectedly succeeded' THEN RAISE; END IF;
      IF SQLERRM NOT LIKE '%guarded database finalization%' THEN RAISE; END IF;
    END;
    IF (SELECT status FROM public.split_bill_settlements
        WHERE id='59000000-0000-4000-8000-000000000005')<>'funded'
       OR (SELECT settlement_status FROM public.split_bills
           WHERE id='59000000-0000-4000-8000-000000000001')<>'funded' THEN
      RAISE EXCEPTION 'Rejected direct completion changed funded settlement';
    END IF;
    -- Direct INSERT must not create a settlement already marked completed.
    INSERT INTO public.split_bills
      (id,creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
    VALUES
      ('59200000-0000-4000-8000-000000000001',
       '59000000-0000-4000-8000-000000000002',
       'QA direct settlement insert guard',1,'NGN','open','ngn_vendor','funded');
    BEGIN
      INSERT INTO public.split_bill_settlements
        (id,bill_id,expected_amount,collected_amount,status,funded_at,completed_at)
      VALUES
        ('59200000-0000-4000-8000-000000000005',
         '59200000-0000-4000-8000-000000000001',1,1,'completed',now(),now());
      RAISE EXCEPTION 'Direct completed settlement INSERT unexpectedly succeeded';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Direct completed settlement INSERT unexpectedly succeeded' THEN RAISE; END IF;
      IF SQLERRM NOT LIKE '%guarded database finalization%' THEN RAISE; END IF;
    END;

    -- Direct INSERT must not create a bill already marked settlement-completed.
    BEGIN
      INSERT INTO public.split_bills
        (id,creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
      VALUES
        ('59300000-0000-4000-8000-000000000001',
         '59000000-0000-4000-8000-000000000002',
         'QA direct bill insert guard',1,'NGN','open','ngn_vendor','completed');
      RAISE EXCEPTION 'Direct completed bill INSERT unexpectedly succeeded';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Direct completed bill INSERT unexpectedly succeeded' THEN RAISE; END IF;
      IF SQLERRM NOT LIKE '%guarded database finalization%' THEN RAISE; END IF;
    END;

    IF has_function_privilege('authenticated',
       'public.finalize_ngn_vendor_split_settlement(uuid,uuid)','EXECUTE')
       OR NOT has_function_privilege('service_role',
       'public.finalize_ngn_vendor_split_settlement(uuid,uuid)','EXECUTE') THEN
      RAISE EXCEPTION 'Settlement finalization execute permissions are not restricted to service_role';
    END IF;

    -- Defense in depth: even a direct invocation under an authenticated JWT
    -- role must be rejected by the SECURITY DEFINER function itself.
    PERFORM set_config('request.jwt.claim.role','authenticated',true);
    BEGIN
      PERFORM public.finalize_ngn_vendor_split_settlement(
        '59000000-0000-4000-8000-000000000005',v_attempt_id
      );
      RAISE EXCEPTION 'Authenticated role unexpectedly finalized vendor settlement';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM='Authenticated role unexpectedly finalized vendor settlement' THEN RAISE; END IF;
      IF SQLERRM NOT LIKE '%Service role required%' THEN RAISE; END IF;
    END;
    PERFORM set_config('request.jwt.claim.role','service_role',true);
    IF (SELECT status FROM public.split_bill_settlements
        WHERE id='59000000-0000-4000-8000-000000000005')<>'funded' THEN
      RAISE EXCEPTION 'Rejected authenticated finalization changed settlement state';
    END IF;

    IF has_table_privilege('service_role',
       'public.ngn_vendor_settlement_finalization_guards','INSERT')
       OR has_table_privilege('service_role',
       'public.ngn_vendor_settlement_finalization_guards','UPDATE')
       OR has_table_privilege('service_role',
       'public.ngn_vendor_settlement_finalization_guards','DELETE') THEN
      RAISE EXCEPTION 'Service role must not write transaction-scoped finalization guards directly';
    END IF;
    -- The CI workflow races independent PostgreSQL sessions against this
    -- committed successful attempt; until that guarded call, remain funded.
    IF (SELECT status FROM public.split_bill_settlements
        WHERE id='59000000-0000-4000-8000-000000000005')<>'funded'
       OR (SELECT settlement_status FROM public.split_bills
           WHERE id='59000000-0000-4000-8000-000000000001')<>'funded' THEN
      RAISE EXCEPTION 'Successful attempt must remain funded until finalization';
    END IF;
    IF (SELECT amount FROM public.split_bill_vendor_payout_preparations WHERE id=v_id)<>100 THEN
      RAISE EXCEPTION 'Attempt lifecycle mutated immutable preparation';
    END IF;
  END;

END $$;

COMMIT;
