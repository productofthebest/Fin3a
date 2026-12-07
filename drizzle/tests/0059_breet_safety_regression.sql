-- Breet database regression tests.
-- Run against a disposable migrated Supabase/PostgreSQL database with psql:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f drizzle/tests/0059_breet_safety_regression.sql
-- The transaction is rolled back; no fixture or wallet data is retained.
BEGIN;

DO $$
DECLARE
  _prefix text := 'breet-audit-' || gen_random_uuid()::text;
  _result jsonb;
  _ledger_before bigint;
  _ledger_after bigint;
  _transaction public.breet_webhook_transactions%ROWTYPE;
  _rejected boolean := false;
BEGIN
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  SELECT count(*) INTO _ledger_before FROM public.account_ledger;

  -- Unknown/future event types are stored for evidence only.
  _result := public.record_breet_webhook_event(
    _prefix || '-unknown', 'trade.future_event', now(), _prefix || '-unknown-trade',
    '46.101.201.155'::inet, jsonb_build_object('event','trade.future_event')
  );
  IF _result->>'outcome' IS DISTINCT FROM 'untracked' THEN
    RAISE EXCEPTION 'Unknown event was not retained as untracked: %', _result;
  END IF;
  IF EXISTS (SELECT 1 FROM public.breet_webhook_transactions WHERE provider_id = _prefix || '-unknown-trade') THEN
    RAISE EXCEPTION 'Unknown event changed transaction ordering state';
  END IF;

  -- Exact duplicate event IDs return duplicate and do not create another event.
  _result := public.record_breet_webhook_event(
    _prefix || '-duplicate', 'trade.pending', now(), _prefix || '-duplicate-trade',
    '46.101.201.155'::inet, jsonb_build_object('event','trade.pending')
  );
  IF _result->>'status' IS DISTINCT FROM 'stored' THEN RAISE EXCEPTION 'First event was not stored: %', _result; END IF;

  _result := public.record_breet_webhook_event(
    _prefix || '-duplicate', 'trade.pending', now(), _prefix || '-duplicate-trade',
    '46.101.201.155'::inet, jsonb_build_object('event','trade.pending')
  );
  IF _result->>'status' IS DISTINCT FROM 'duplicate' THEN RAISE EXCEPTION 'Duplicate delivery was not deduplicated: %', _result; END IF;

  -- A completed event is terminal; a later pending event must not regress it.
  _result := public.record_breet_webhook_event(
    _prefix || '-pending', 'trade.pending', now() - interval '2 minutes', _prefix || '-ordered-trade',
    '46.101.201.155'::inet, jsonb_build_object('event','trade.pending')
  );
  IF _result->>'outcome' IS DISTINCT FROM 'applied' THEN RAISE EXCEPTION 'Pending event was not applied: %', _result; END IF;

  _result := public.record_breet_webhook_event(
    _prefix || '-completed', 'trade.completed', now() - interval '1 minute', _prefix || '-ordered-trade',
    '46.101.201.155'::inet, jsonb_build_object('event','trade.completed')
  );
  IF _result->>'outcome' IS DISTINCT FROM 'applied' THEN RAISE EXCEPTION 'Completed event was not applied: %', _result; END IF;

  _result := public.record_breet_webhook_event(
    _prefix || '-late-pending', 'trade.pending', now(), _prefix || '-ordered-trade',
    '46.101.201.155'::inet, jsonb_build_object('event','trade.pending')
  );
  IF _result->>'outcome' IS DISTINCT FROM 'terminal_ignored' THEN
    RAISE EXCEPTION 'Terminal transaction regressed after a later pending event: %', _result;
  END IF;

  SELECT * INTO _transaction
  FROM public.breet_webhook_transactions
  WHERE transaction_kind = 'trade' AND provider_id = _prefix || '-ordered-trade';
  IF NOT FOUND OR _transaction.last_event_type <> 'trade.completed' OR NOT _transaction.terminal THEN
    RAISE EXCEPTION 'Completed transaction state was not retained';
  END IF;

  -- The webhook evidence function must never create or alter wallet ledger rows.
  SELECT count(*) INTO _ledger_after FROM public.account_ledger;
  IF _ledger_after <> _ledger_before THEN
    RAISE EXCEPTION 'Breet webhook evidence changed account_ledger';
  END IF;

  -- Source-IP allowlist is enforced again at the database boundary.
  BEGIN
    PERFORM public.record_breet_webhook_event(
      _prefix || '-bad-ip', 'trade.pending', now(), _prefix || '-bad-ip-trade',
      '127.0.0.1'::inet, jsonb_build_object('event','trade.pending')
    );
  EXCEPTION WHEN others THEN
    _rejected := true;
  END;
  IF NOT _rejected THEN RAISE EXCEPTION 'Database accepted a webhook from an untrusted source IP'; END IF;
END $$;

ROLLBACK;
