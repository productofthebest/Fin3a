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
  _admin_id uuid;
  _symbol text := 'AUDIT' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  _network text := 'AUDIT-' || gen_random_uuid()::text;
  _provider_id text := 'audit-provider-' || gen_random_uuid()::text;
  _identifier text := 'audit-identifier-' || gen_random_uuid()::text;
  _asset_id text;
  _identity_rejected boolean := false;
  _legacy_asset_count integer;
  _verification_amount_credited numeric;
BEGIN
  -- The five pre-Breet production assets must retain their active setting.
  SELECT count(*) INTO _legacy_asset_count
  FROM public.crypto_assets
  WHERE provider_asset_id IS NULL
    AND symbol IN ('BTC', 'ETH', 'USDC', 'USDT');
  IF _legacy_asset_count <> 5 OR EXISTS (
    SELECT 1 FROM public.crypto_assets
    WHERE provider_asset_id IS NULL
      AND symbol IN ('BTC', 'ETH', 'USDC', 'USDT')
      AND (active IS DISTINCT FROM true OR provider_is_active IS DISTINCT FROM false)
  ) THEN
    RAISE EXCEPTION 'Legacy crypto catalogue rows were unexpectedly changed or made deposit-eligible';
  END IF;

  -- Exercise the catalogue RPC as a real seeded admin; no production data is changed.
  SELECT user_id INTO _admin_id FROM public.user_roles WHERE role = 'admin' LIMIT 1;
  IF _admin_id IS NULL THEN
    RAISE EXCEPTION 'Database test requires at least one seeded administrator';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', _admin_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  _asset_id := 'audit-asset-' || gen_random_uuid()::text;
  PERFORM public.admin_sync_breet_crypto_assets(jsonb_build_array(jsonb_build_object(
    'id', _asset_id, 'identifier', _identifier, 'symbol', _symbol,
    'name', 'Audit-only asset', 'network', _network, 'minimum', 1, 'isActive', true
  )));

  -- Same ticker/network with a different Breet identity must fail closed.
  BEGIN
    PERFORM public.admin_sync_breet_crypto_assets(jsonb_build_array(jsonb_build_object(
      'id', 'audit-conflicting-' || gen_random_uuid()::text,
      'identifier', 'different-' || gen_random_uuid()::text,
      'symbol', _symbol, 'name', 'Conflicting audit asset',
      'network', _network, 'minimum', 1, 'isActive', true
    )));
  EXCEPTION WHEN others THEN
    _identity_rejected := true;
  END;
  IF NOT _identity_rejected THEN
    RAISE EXCEPTION 'Catalogue sync accepted a different provider identity for an existing symbol/network';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.crypto_assets
    WHERE symbol = _symbol AND network = _network
      AND provider_asset_id = _asset_id AND provider_identifier = _identifier
  ) THEN
    RAISE EXCEPTION 'Catalogue identity changed after a rejected conflicting sync';
  END IF;

  -- Switch to the service-role claim for the webhook RPC checks.
  PERFORM set_config('request.jwt.claim.sub', '', true);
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

  -- Fetch Transaction By ID does not document amountCredited. Record the
  -- independently returned amountReceived while leaving amount_credited null.
  _result := public.record_breet_webhook_event(
    _prefix || '-verify-completed', 'trade.completed', now(), _prefix || '-verified-trade',
    '46.101.201.155'::inet,
    jsonb_build_object('event','trade.completed','amountCredited',20.88)
  );
  IF _result->>'outcome' IS DISTINCT FROM 'applied' THEN
    RAISE EXCEPTION 'Verification fixture completion event was not applied: %', _result;
  END IF;
  PERFORM public.record_breet_transaction_verification(
    _prefix || '-verify-completed',
    _prefix || '-verified-trade',
    'provider_verified',
    'completed',
    true,
    true,
    'ngn',
    NULL,
    21.379427842514175,
    '6DKYpZfd86BUDTjPe4E3JEGwnYW99KU3NDazk7BjpN8V',
    '67063f653b4a1f6c7a60ec57'
  );
  SELECT amount_credited INTO _verification_amount_credited
  FROM public.breet_transaction_verifications
  WHERE event_id = _prefix || '-verify-completed';
  IF NOT FOUND OR _verification_amount_credited IS NOT NULL THEN
    RAISE EXCEPTION 'Undocumented Fetch Transaction By ID amountCredited was stored as provider evidence';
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
