-- Basic database-level assertions. Expanded lifecycle/concurrency suites are
-- added only after the complete historical schema applies successfully.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.split_bill_settlements'::regclass
      AND conname='split_bill_settlements_collected_amount_check'
  ) AND NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.split_bill_settlements'::regclass
      AND pg_get_constraintdef(oid) ILIKE '%collected_amount%'
  ) THEN
    RAISE EXCEPTION 'Collected amount upper-bound constraint missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.split_bill_settlement_holds'::regclass
      AND tgname='split_bill_settlement_hold_validate'
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'Settlement hold ownership validation trigger missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.split_bill_settlement_ledger'::regclass
      AND tgname='split_bill_settlement_ledger_immutable'
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'Settlement ledger immutability trigger missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='split_bill_settlements'
      AND column_name='vendor_beneficiary_id'
  ) THEN
    RAISE EXCEPTION 'Immutable vendor beneficiary snapshot column missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.split_bill_vendor_beneficiaries'::regclass
      AND tgname='split_bill_vendor_beneficiary_immutable'
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'Vendor beneficiary immutability trigger missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.split_bill_settlements'::regclass
      AND tgname='split_bill_settlement_beneficiary_immutable'
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'Settlement beneficiary binding immutability trigger missing';
  END IF;
END $$;
