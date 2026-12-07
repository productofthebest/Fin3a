-- Security/ACL/RLS contract for NGN vendor Split Bill.
-- Execute only in the disposable PostgreSQL integration database.
DO $$
DECLARE
  t text;
  f record;
BEGIN
  -- Every financial/beneficiary table must have RLS enabled.
  FOREACH t IN ARRAY ARRAY[
    'split_bill_vendor_beneficiaries',
    'split_bill_vendor_bank_secrets',
    'split_bill_settlements',
    'split_bill_participant_payments',
    'split_bill_settlement_holds',
    'split_bill_settlement_ledger',
    'split_bill_vendor_payout_preparations',
    'split_bill_vendor_payout_attempts'
  ] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid=to_regclass('public.'||t)) THEN
      RAISE EXCEPTION 'RLS is not enabled on public.%',t;
    END IF;
  END LOOP;

  -- Payout preparations are readable only through the authenticated read policy;
  -- attempts are server-only. Neither table may be mutated directly by API roles.
  IF NOT has_table_privilege('authenticated',
       'public.split_bill_vendor_payout_preparations','SELECT')
     OR has_table_privilege('anon',
       'public.split_bill_vendor_payout_preparations','SELECT')
     OR has_table_privilege('authenticated',
       'public.split_bill_vendor_payout_preparations','INSERT')
     OR has_table_privilege('authenticated',
       'public.split_bill_vendor_payout_preparations','UPDATE')
     OR has_table_privilege('authenticated',
       'public.split_bill_vendor_payout_preparations','DELETE')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_preparations','INSERT')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_preparations','UPDATE')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_preparations','DELETE')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_preparations','TRUNCATE') THEN
    RAISE EXCEPTION 'Payout preparation table privileges are too broad';
  END IF;
  IF has_table_privilege('anon',
       'public.split_bill_vendor_payout_attempts','SELECT')
     OR has_table_privilege('authenticated',
       'public.split_bill_vendor_payout_attempts','SELECT')
     OR has_table_privilege('anon',
       'public.split_bill_vendor_payout_attempts','INSERT')
     OR has_table_privilege('authenticated',
       'public.split_bill_vendor_payout_attempts','INSERT')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_attempts','INSERT')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_attempts','UPDATE')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_attempts','DELETE')
     OR has_table_privilege('service_role',
       'public.split_bill_vendor_payout_attempts','TRUNCATE')
     OR NOT has_table_privilege('service_role',
       'public.split_bill_vendor_payout_attempts','SELECT') THEN
    RAISE EXCEPTION 'Payout attempt table privileges are too broad';
  END IF;

  -- Encrypted bank account data must not be readable or writable by client roles.
  IF has_table_privilege('anon','public.split_bill_vendor_bank_secrets','SELECT')
     OR has_table_privilege('authenticated','public.split_bill_vendor_bank_secrets','SELECT')
     OR has_table_privilege('anon','public.split_bill_vendor_bank_secrets','INSERT')
     OR has_table_privilege('authenticated','public.split_bill_vendor_bank_secrets','INSERT')
     OR has_table_privilege('anon','public.split_bill_vendor_bank_secrets','UPDATE')
     OR has_table_privilege('authenticated','public.split_bill_vendor_bank_secrets','UPDATE') THEN
    RAISE EXCEPTION 'Client role has direct access to encrypted vendor bank secrets';
  END IF;

  -- Authenticated users may inspect beneficiary metadata only; they cannot
  -- create, alter or delete the server-verified beneficiary record.
  IF has_table_privilege('authenticated','public.split_bill_vendor_beneficiaries','INSERT')
     OR has_table_privilege('authenticated','public.split_bill_vendor_beneficiaries','UPDATE')
     OR has_table_privilege('authenticated','public.split_bill_vendor_beneficiaries','DELETE')
     OR has_table_privilege('anon','public.split_bill_vendor_beneficiaries','SELECT') THEN
    RAISE EXCEPTION 'Beneficiary metadata client privileges are too broad';
  END IF;

  -- Client roles must not write the settlement, payment, hold or immutable journal
  -- tables directly; financial transitions must pass through the RPC boundary.
  FOREACH t IN ARRAY ARRAY[
    'split_bill_settlements',
    'split_bill_participant_payments',
    'split_bill_settlement_holds',
    'split_bill_settlement_ledger'
  ] LOOP
    IF has_table_privilege('anon','public.'||t,'SELECT')
       OR has_table_privilege('authenticated','public.'||t,'INSERT')
       OR has_table_privilege('authenticated','public.'||t,'UPDATE')
       OR has_table_privilege('authenticated','public.'||t,'DELETE')
       OR has_table_privilege('anon','public.'||t,'INSERT')
       OR has_table_privilege('anon','public.'||t,'UPDATE')
       OR has_table_privilege('anon','public.'||t,'DELETE') THEN
      RAISE EXCEPTION 'Direct client table privileges are too broad on public.%',t;
    END IF;
  END LOOP;

  -- Participant-facing RPCs: authenticated only.
  IF NOT has_function_privilege('authenticated',
       'public.respond_to_ngn_vendor_split_bill(uuid,text)','EXECUTE')
     OR has_function_privilege('anon',
       'public.respond_to_ngn_vendor_split_bill(uuid,text)','EXECUTE')
     OR NOT has_function_privilege('authenticated',
       'public.authorize_ngn_vendor_split_payment(uuid,text)','EXECUTE')
     OR has_function_privilege('anon',
       'public.authorize_ngn_vendor_split_payment(uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'Participant RPC execute grants are incorrect';
  END IF;

  -- Privileged collection, release, abort, refund and audit RPCs: service role
  -- only. Authenticated and anon must not be able to call these functions.
  FOR f IN
    SELECT p.oid::regprocedure AS signature
    FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname IN (
      'confirm_ngn_vendor_split_collection',
      'release_failed_ngn_vendor_split_reservation',
      'abort_ngn_vendor_split_settlement',
      'refund_ngn_vendor_split_collection',
      'audit_ngn_vendor_split_settlement',
      'register_ngn_vendor_split_beneficiary'
    )
  LOOP
    IF has_function_privilege('authenticated',f.signature,'EXECUTE')
       OR has_function_privilege('anon',f.signature,'EXECUTE')
       OR NOT has_function_privilege('service_role',f.signature,'EXECUTE') THEN
      RAISE EXCEPTION 'Privileged RPC grants are incorrect for %',f.signature;
    END IF;
  END LOOP;

  -- SECURITY DEFINER routines must pin search_path to avoid object-shadowing.
  IF EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.proname IN (
        'respond_to_ngn_vendor_split_bill',
        'authorize_ngn_vendor_split_payment',
        'confirm_ngn_vendor_split_collection',
        'release_failed_ngn_vendor_split_reservation',
        'abort_ngn_vendor_split_settlement',
        'refund_ngn_vendor_split_collection',
        'audit_ngn_vendor_split_settlement',
        'register_ngn_vendor_split_beneficiary'
      )
      AND p.prosecdef
      AND NOT EXISTS (
        SELECT 1 FROM unnest(COALESCE(p.proconfig,ARRAY[]::text[])) setting
        WHERE setting='search_path=public'
      )
  ) THEN
    RAISE EXCEPTION 'A SECURITY DEFINER Split Bill RPC has an unsafe search_path';
  END IF;
END $$;
