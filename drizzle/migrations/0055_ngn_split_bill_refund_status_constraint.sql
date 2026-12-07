-- Preserve the original collection timestamp after a refund.
-- A refunded payment was collected before being refunded, so collected_at
-- remains populated as immutable lifecycle evidence.
DO $$
DECLARE
  constraint_name text;
BEGIN
  SELECT c.conname INTO constraint_name
  FROM pg_constraint c
  WHERE c.conrelid='public.split_bill_participant_payments'::regclass
    AND c.contype='c'
    AND pg_get_constraintdef(c.oid) LIKE '%collected_at%'
    AND pg_get_constraintdef(c.oid) LIKE '%collected%';
  IF constraint_name IS NULL THEN
    RAISE EXCEPTION 'Could not locate participant payment collected_at status constraint';
  END IF;
  EXECUTE format('ALTER TABLE public.split_bill_participant_payments DROP CONSTRAINT %I',constraint_name);
END $$;

ALTER TABLE public.split_bill_participant_payments
  ADD CONSTRAINT split_bill_participant_payments_collected_at_state_check
  CHECK ((status IN ('collected','refunded')) = (collected_at IS NOT NULL));
