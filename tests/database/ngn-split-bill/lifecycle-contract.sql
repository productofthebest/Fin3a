-- Behavioural tests run only against disposable PostgreSQL CI database.
BEGIN;
DO $$
DECLARE
 c uuid := '10000000-0000-4000-8000-000000000001';
 a uuid := '10000000-0000-4000-8000-000000000002';
 b uuid := '10000000-0000-4000-8000-000000000003';
 bill uuid; pa uuid; pb uuid; aa uuid; ab uuid; paya uuid; payb uuid; n int; r jsonb;
BEGIN
 INSERT INTO public.split_bills(creator_id,title,total_amount,currency,status,settlement_mode,settlement_status)
 VALUES(c,'QA lifecycle',100,'NGN','open','ngn_vendor','awaiting_acceptance') RETURNING id INTO bill;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount) VALUES(bill,a,50) RETURNING id INTO pa;
 INSERT INTO public.split_bill_participants(bill_id,user_id,amount) VALUES(bill,b,50) RETURNING id INTO pb;
 INSERT INTO public.split_bill_settlements(bill_id,expected_amount,status) VALUES(bill,100,'awaiting_acceptance');
 INSERT INTO public.split_bill_vendor_beneficiaries(bill_id,created_by,bank_code,bank_name,account_name,account_number_last4,verification_status,verified_at) VALUES(bill,c,'044','Access Bank','QA Vendor','1234','verified',now()) RETURNING id INTO aa;
 INSERT INTO public.split_bill_vendor_bank_secrets(beneficiary_id,account_number_ciphertext,encryption_key_version) VALUES(aa,decode(repeat('00',38),'hex'),'v1');
 INSERT INTO public.accounts(user_id,currency) VALUES(a,'NGN') RETURNING id INTO aa;
 INSERT INTO public.accounts(user_id,currency) VALUES(b,'NGN') RETURNING id INTO ab;
 INSERT INTO public.account_ledger(user_id,account_id,kind,status,amount,currency,provider,provider_ref)
 VALUES(a,aa,'deposit','completed',100,'NGN','qa','qa-a-deposit'),
       (b,ab,'deposit','completed',100,'NGN','qa','qa-b-deposit');
 SELECT count(*) INTO n FROM public.account_ledger;

 PERFORM set_config('request.jwt.claim.sub',a::text,true);
 r:=public.respond_to_ngn_vendor_split_bill(pa,'accept');
 IF r->>'status'<>'accepted' THEN RAISE EXCEPTION 'Acceptance A failed: %',r; END IF;
 IF (SELECT count(*) FROM public.account_ledger)<>n THEN RAISE EXCEPTION 'Acceptance debited wallet'; END IF;
 PERFORM set_config('request.jwt.claim.sub',b::text,true);
 r:=public.respond_to_ngn_vendor_split_bill(pb,'accept');
 IF r->>'status'<>'all_accepted' THEN RAISE EXCEPTION 'Acceptance B failed: %',r; END IF;
 IF (SELECT count(*) FROM public.account_ledger)<>n THEN RAISE EXCEPTION 'Acceptance debited wallet'; END IF;

 PERFORM set_config('request.jwt.claim.sub',a::text,true);
 r:=public.authorize_ngn_vendor_split_payment(pa,'qa-idempotency-key-user-a-01');
 IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Authorisation failed: %',r; END IF;
 paya:=(r->>'payment_id')::uuid;
 r:=public.authorize_ngn_vendor_split_payment(pa,'qa-idempotency-key-user-a-01');
 IF (r->>'payment_id')::uuid<>paya THEN RAISE EXCEPTION 'Duplicate authorisation created another payment'; END IF;
 IF (SELECT count(*) FROM public.split_bill_settlement_holds WHERE payment_id=paya)<>1 THEN RAISE EXCEPTION 'Duplicate hold'; END IF;

 PERFORM set_config('request.jwt.claim.role','service_role',true);
 r:=public.confirm_ngn_vendor_split_collection(paya,'qa-collection-reference-a');
 IF r->>'status'<>'collected' THEN RAISE EXCEPTION 'Collection failed: %',r; END IF;
 r:=public.confirm_ngn_vendor_split_collection(paya,'qa-collection-reference-a');
 IF r->>'status'<>'collected' THEN RAISE EXCEPTION 'Collection retry failed: %',r; END IF;

 PERFORM set_config('request.jwt.claim.sub',b::text,true);
 r:=public.authorize_ngn_vendor_split_payment(pb,'qa-idempotency-key-user-b-01');
 IF r->>'status'<>'reserved' THEN RAISE EXCEPTION 'Authorisation B failed: %',r; END IF;
 payb:=(r->>'payment_id')::uuid;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 r:=public.confirm_ngn_vendor_split_collection(payb,'qa-collection-reference-b');
 IF r->>'status'<>'fully_funded' THEN RAISE EXCEPTION 'Full funding failed: %',r; END IF;
 r:=public.audit_ngn_vendor_split_settlement(bill);
 IF r->>'status'<>'consistent' THEN RAISE EXCEPTION 'Audit failed before refunds: %',r; END IF;

 r:=public.abort_ngn_vendor_split_settlement(bill,'qa-abort-reference-001');
 IF r->>'status'<>'cancelled' THEN RAISE EXCEPTION 'Abort failed: %',r; END IF;
 r:=public.refund_ngn_vendor_split_collection(paya,'qa-refund-reference-a');
 IF r->>'status'<>'refunded' THEN RAISE EXCEPTION 'Refund A failed: %',r; END IF;
 r:=public.refund_ngn_vendor_split_collection(paya,'qa-refund-reference-a');
 IF r->>'duplicate'<>'true' THEN RAISE EXCEPTION 'Refund retry not idempotent: %',r; END IF;
 r:=public.refund_ngn_vendor_split_collection(payb,'qa-refund-reference-b');
 IF r->>'status'<>'refunded' THEN RAISE EXCEPTION 'Refund B failed: %',r; END IF;
 r:=public.audit_ngn_vendor_split_settlement(bill);
 IF r->>'status'<>'consistent' THEN RAISE EXCEPTION 'Audit failed after refunds: %',r; END IF;
 IF (SELECT collected_amount FROM public.split_bill_settlements WHERE bill_id=bill)<>0 THEN RAISE EXCEPTION 'Refunds did not clear settlement'; END IF;
END $$;
ROLLBACK;
