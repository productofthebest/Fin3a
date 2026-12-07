-- Failure-path tests on disposable PostgreSQL only.
BEGIN;
DO $$
DECLARE
 c uuid := '20000000-0000-4000-8000-000000000001';
 a uuid := '20000000-0000-4000-8000-000000000002';
 b uuid := '20000000-0000-4000-8000-000000000003';
 bill uuid; pa uuid; pb uuid; beneficiary uuid; acct uuid; pay uuid; r jsonb;
BEGIN
 -- Insufficient balance must not create a payment or wallet reservation.
 INSERT INTO public.split_bills(creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
 VALUES(c,'QA insufficient balance',100,'NGN','open','ngn_vendor','awaiting_acceptance') RETURNING id INTO bill;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount,acceptance_status)
 VALUES(bill,a,50,'accepted') RETURNING id INTO pa;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount,acceptance_status)
 VALUES(bill,b,50,'accepted') RETURNING id INTO pb;
 INSERT INTO public.split_bill_settlements(bill_id,expected_amount,status)
 VALUES(bill,100,'awaiting_payment');
 INSERT INTO public.split_bill_vendor_beneficiaries(bill_id,created_by,bank_code,bank_name,account_name,account_number_last4,verification_status,verified_at) VALUES(bill,c,'044','Access Bank','QA Vendor','1234','verified',now()) RETURNING id INTO beneficiary;
 INSERT INTO public.split_bill_vendor_bank_secrets(beneficiary_id,account_number_ciphertext,encryption_key_version) VALUES(beneficiary,decode(repeat('00',38),'hex'),'v1');
 INSERT INTO public.accounts(user_id,currency) VALUES(a,'NGN') RETURNING id INTO acct;
 INSERT INTO public.account_ledger(user_id,account_id,kind,status,amount,currency,provider,provider_ref)
 VALUES(a,acct,'deposit','completed',10,'NGN','qa','qa-insufficient-deposit');
 PERFORM set_config('request.jwt.claim.sub',a::text,true);
 r:=public.authorize_ngn_vendor_split_payment(pa,'qa-insufficient-funds-key-01');
 IF r->>'status'<>'insufficient_funds' THEN RAISE EXCEPTION 'Expected insufficient_funds, got %',r; END IF;
 IF EXISTS(SELECT 1 FROM public.split_bill_participant_payments WHERE participant_id=pa) THEN
   RAISE EXCEPTION 'Insufficient funds created a payment attempt';
 END IF;
 IF EXISTS(SELECT 1 FROM public.account_ledger WHERE account_id=acct AND kind='withdrawal') THEN
   RAISE EXCEPTION 'Insufficient funds created a wallet debit/reservation';
 END IF;

 -- A declined participant cancels the settlement without debiting anyone.
 INSERT INTO public.split_bills(creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
 VALUES(c,'QA declined participant',100,'NGN','open','ngn_vendor','awaiting_acceptance') RETURNING id INTO bill;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount)
 VALUES(bill,a,50) RETURNING id INTO pa;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount)
 VALUES(bill,b,50) RETURNING id INTO pb;
 INSERT INTO public.split_bill_settlements(bill_id,expected_amount,status)
 VALUES(bill,100,'awaiting_acceptance');
 PERFORM set_config('request.jwt.claim.sub',a::text,true);
 r:=public.respond_to_ngn_vendor_split_bill(pa,'decline');
 IF r->>'status'<>'cancelled' THEN RAISE EXCEPTION 'Decline did not cancel bill: %',r; END IF;
 IF (SELECT status FROM public.split_bill_settlements WHERE bill_id=bill)<>'cancelled' THEN
   RAISE EXCEPTION 'Decline did not cancel settlement';
 END IF;
 IF EXISTS(SELECT 1 FROM public.split_bill_participant_payments WHERE bill_id=bill) THEN
   RAISE EXCEPTION 'Declined bill unexpectedly has payment attempts';
 END IF;

 -- A verified failed collection releases only the pending reservation
 -- and keeps the bill open for a fresh explicit authorisation; it must not
 -- mark the debit completed or strand the participant in a cancelled bill.
 INSERT INTO public.split_bills(creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
 VALUES(c,'QA failed reservation',100,'NGN','open','ngn_vendor','awaiting_acceptance') RETURNING id INTO bill;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount,acceptance_status)
 VALUES(bill,a,50,'accepted') RETURNING id INTO pa;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount,acceptance_status)
 VALUES(bill,b,50,'accepted') RETURNING id INTO pb;
 INSERT INTO public.split_bill_settlements(bill_id,expected_amount,status)
 VALUES(bill,100,'awaiting_payment');
 INSERT INTO public.split_bill_vendor_beneficiaries(bill_id,created_by,bank_code,bank_name,account_name,account_number_last4,verification_status,verified_at) VALUES(bill,c,'044','Access Bank','QA Vendor','1234','verified',now()) RETURNING id INTO beneficiary;
 INSERT INTO public.split_bill_vendor_bank_secrets(beneficiary_id,account_number_ciphertext,encryption_key_version) VALUES(beneficiary,decode(repeat('00',38),'hex'),'v1');
 SELECT id INTO acct FROM public.accounts WHERE user_id=a AND currency='NGN';
 INSERT INTO public.account_ledger(user_id,account_id,kind,status,amount,currency,provider,provider_ref)
 VALUES(a,acct,'deposit','completed',100,'NGN','qa','qa-failure-deposit');
 PERFORM set_config('request.jwt.claim.sub',a::text,true);
 r:=public.authorize_ngn_vendor_split_payment(pa,'qa-failure-reserve-key-01');
 IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Could not create reservation for failure test: %',r; END IF;
 pay:=(r->>'payment_id')::uuid;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 r:=public.release_failed_ngn_vendor_split_reservation(pay,'qa-provider-failure-01');
 IF r->>'status'<>'released' THEN RAISE EXCEPTION 'Failed reservation not released: %',r; END IF;
 IF (SELECT status FROM public.split_bill_participant_payments WHERE id=pay)<>'failed' THEN
   RAISE EXCEPTION 'Payment attempt not marked failed';
 END IF;
 IF (SELECT status FROM public.account_ledger WHERE id=(SELECT ledger_id FROM public.split_bill_participant_payments WHERE id=pay))<>'failed' THEN
   RAISE EXCEPTION 'Wallet reservation not marked failed';
 END IF;
 IF (SELECT status FROM public.split_bill_settlements WHERE bill_id=bill)<>'awaiting_payment' THEN
   RAISE EXCEPTION 'Failed reservation did not leave settlement retryable';
 END IF;
 IF (SELECT status FROM public.split_bills WHERE id=bill)<>'open' THEN
   RAISE EXCEPTION 'Failed reservation unexpectedly closed the vendor bill';
 END IF;
 r:=public.release_failed_ngn_vendor_split_reservation(pay,'qa-provider-failure-01');
 IF r->>'status'<>'failed' OR r->>'duplicate'<>'true' THEN
   RAISE EXCEPTION 'Duplicate failure release is not idempotent: %',r;
 END IF;

 -- A new explicit authorisation after definitive failure creates one new
 -- attempt and one fresh reservation; the old attempt remains failed.
 PERFORM set_config('request.jwt.claim.sub',a::text,true);
 r:=public.authorize_ngn_vendor_split_payment(pa,'qa-failure-retry-key-0001');
 IF r->>'status'<>'reserved' THEN
   RAISE EXCEPTION 'Explicit retry after failed reservation was rejected: %',r;
 END IF;
 IF (SELECT count(*) FROM public.split_bill_participant_payments
     WHERE participant_id=pa AND status='failed')<>1 THEN
   RAISE EXCEPTION 'Original failed payment attempt was not preserved';
 END IF;
 IF (SELECT count(*) FROM public.split_bill_participant_payments
     WHERE participant_id=pa AND status='reserved')<>1 THEN
   RAISE EXCEPTION 'Retry did not create exactly one active payment attempt';
 END IF;
 IF (SELECT count(*) FROM public.split_bill_settlement_holds
     WHERE participant_id=pa AND status='released')<>1 THEN
   RAISE EXCEPTION 'Original failed reservation hold was not preserved as released';
 END IF;
 IF (SELECT count(*) FROM public.split_bill_settlement_holds
     WHERE participant_id=pa AND status='reserved')<>1 THEN
   RAISE EXCEPTION 'Retry did not create exactly one active hold';
 END IF;
END $$;
ROLLBACK;
