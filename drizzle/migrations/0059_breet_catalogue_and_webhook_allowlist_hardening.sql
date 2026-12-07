-- Breet safety remediation: strict catalogue identity and webhook event allowlisting.
-- Additive migration; no fiat, wallet-balance, or ledger mutation path is introduced.

CREATE UNIQUE INDEX IF NOT EXISTS crypto_assets_provider_asset_id_uidx
  ON public.crypto_assets (provider_asset_id)
  WHERE provider_asset_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.admin_sync_breet_crypto_assets(_assets jsonb)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _item jsonb;
  _provider_asset_id text;
  _identifier text;
  _symbol text;
  _name text;
  _network text;
  _minimum numeric;
  _provider_active boolean;
  _existing_id uuid;
  _existing_provider_asset_id text;
  _count integer := 0;
BEGIN
  PERFORM public.admin_require();

  IF jsonb_typeof(_assets) IS DISTINCT FROM 'array' OR jsonb_array_length(_assets) > 100 THEN
    RAISE EXCEPTION 'Invalid Breet asset catalogue';
  END IF;

  -- Reject ambiguous provider identities before changing the current catalogue.
  IF EXISTS (
    SELECT 1
    FROM jsonb_to_recordset(_assets) AS a(id text, identifier text)
    GROUP BY id HAVING count(*) > 1
  ) OR EXISTS (
    SELECT 1
    FROM jsonb_to_recordset(_assets) AS a(id text, identifier text)
    GROUP BY identifier HAVING count(*) > 1
  ) THEN
    RAISE EXCEPTION 'Breet asset catalogue contains duplicate provider identities';
  END IF;

  -- Prevent two administrator syncs from interleaving their deactivate/upsert phases.
  PERFORM pg_advisory_xact_lock(hashtextextended('breet_asset_catalogue_sync', 0));

  UPDATE public.crypto_assets
  SET provider_is_active = false, updated_at = now()
  WHERE provider_asset_id IS NOT NULL;

  FOR _item IN SELECT value FROM jsonb_array_elements(_assets) LOOP
    _provider_asset_id := nullif(btrim(_item->>'id'), '');
    _identifier := nullif(btrim(_item->>'identifier'), '');
    _symbol := upper(nullif(btrim(_item->>'symbol'), ''));
    _name := nullif(btrim(_item->>'name'), '');
    _network := nullif(btrim(_item->>'network'), '');
    _minimum := nullif(_item->>'minimum', '')::numeric;
    _provider_active := COALESCE((_item->>'isActive')::boolean, true);

    IF _provider_asset_id IS NULL OR _identifier IS NULL OR _symbol IS NULL
       OR _name IS NULL OR _network IS NULL OR _minimum IS NULL OR _minimum < 0 THEN
      RAISE EXCEPTION 'Breet returned an invalid asset record';
    END IF;

    -- A provider identifier is the primary identity. Never adopt a row owned by
    -- a different provider identifier merely because symbol/network happen to match.
    SELECT id, provider_asset_id INTO _existing_id, _existing_provider_asset_id
    FROM public.crypto_assets
    WHERE provider_identifier = _identifier
    FOR UPDATE;

    IF _existing_id IS NOT NULL THEN
      IF _existing_provider_asset_id IS DISTINCT FROM _provider_asset_id THEN
        RAISE EXCEPTION 'Breet changed the asset ID for an existing provider identifier';
      END IF;
    ELSE
      SELECT id INTO _existing_id
      FROM public.crypto_assets
      WHERE symbol = _symbol AND network = _network
        AND provider_identifier IS NULL AND provider_asset_id IS NULL
      ORDER BY id
      LIMIT 1
      FOR UPDATE;

      IF _existing_id IS NULL AND EXISTS (
        SELECT 1 FROM public.crypto_assets
        WHERE symbol = _symbol AND network = _network
      ) THEN
        RAISE EXCEPTION 'Crypto catalogue identity conflict for symbol % on network %', _symbol, _network;
      END IF;
    END IF;

    IF _existing_id IS NOT NULL THEN
      UPDATE public.crypto_assets
      SET name = _name,
          min_deposit = _minimum,
          active = CASE WHEN provider_identifier IS NULL THEN _provider_active ELSE active END,
          provider_asset_id = _provider_asset_id,
          provider_identifier = _identifier,
          provider_is_active = _provider_active,
          provider_icon = nullif(_item->>'icon', ''),
          provider_tx_link = nullif(_item->>'txLink', ''),
          provider_flag_fee_usd = nullif(_item->>'flagFeeUSD', '')::numeric,
          provider_asset_type = nullif(_item->>'type', ''),
          provider_is_account_based = CASE WHEN _item ? 'isAccountBased' THEN (_item->>'isAccountBased')::boolean ELSE NULL END,
          provider_confirmations = nullif(_item->>'confirmations', '')::integer,
          provider_rates = CASE WHEN jsonb_typeof(_item->'rate') = 'object' THEN _item->'rate' ELSE NULL END,
          updated_at = now()
      WHERE id = _existing_id;
    ELSE
      INSERT INTO public.crypto_assets
        (symbol, name, network, min_deposit, active, provider_asset_id, provider_identifier,
         provider_is_active, provider_icon, provider_tx_link, provider_flag_fee_usd,
         provider_asset_type, provider_is_account_based, provider_confirmations, provider_rates, updated_at)
      VALUES
        (_symbol, _name, _network, _minimum, _provider_active, _provider_asset_id, _identifier,
         _provider_active, nullif(_item->>'icon', ''), nullif(_item->>'txLink', ''),
         nullif(_item->>'flagFeeUSD', '')::numeric, nullif(_item->>'type', ''),
         CASE WHEN _item ? 'isAccountBased' THEN (_item->>'isAccountBased')::boolean ELSE NULL END,
         nullif(_item->>'confirmations', '')::integer,
         CASE WHEN jsonb_typeof(_item->'rate') = 'object' THEN _item->'rate' ELSE NULL END, now());
    END IF;

    _count := _count + 1;
    _existing_id := NULL;
    _existing_provider_asset_id := NULL;
  END LOOP;

  INSERT INTO public.admin_audit_log (admin_id, action, detail)
  VALUES (auth.uid(), 'sync_breet_crypto_assets', jsonb_build_object('synced_count', _count));
  RETURN _count;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_breet_webhook_event(
  _event_id text,
  _event_type text,
  _event_time timestamptz,
  _provider_id text,
  _source_ip inet,
  _payload jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _kind text;
  _terminal_event boolean := false;
  _existing public.breet_webhook_transactions;
  _outcome text := 'untracked';
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _event_id IS NULL OR length(_event_id) NOT BETWEEN 1 AND 160
     OR _event_type IS NULL OR length(_event_type) NOT BETWEEN 1 AND 80
     OR _event_time IS NULL OR _source_ip IS NULL
     OR jsonb_typeof(_payload) IS DISTINCT FROM 'object'
     OR octet_length(_payload::text) > 65536 THEN
    RAISE EXCEPTION 'Invalid Breet webhook event';
  END IF;
  IF NOT (_source_ip IN ('46.101.201.155'::inet,'46.101.225.109'::inet,'46.101.225.97'::inet,'46.101.225.251'::inet,'159.89.20.62'::inet)) THEN
    RAISE EXCEPTION 'Untrusted Breet source IP';
  END IF;

  -- Serialize duplicate event IDs as well as first-time transaction events.
  -- A retry waits for the first insert to commit, then returns duplicate cleanly.
  PERFORM pg_advisory_xact_lock(hashtextextended('breet_event:' || _event_id, 0));
  IF EXISTS (SELECT 1 FROM public.breet_webhook_events WHERE event_id = _event_id) THEN
    RETURN jsonb_build_object('status','duplicate');
  END IF;

  CASE _event_type
    WHEN 'trade.pending' THEN _kind := 'trade';
    WHEN 'trade.completed' THEN _kind := 'trade'; _terminal_event := true;
    WHEN 'trade.flagged' THEN _kind := 'trade';
    WHEN 'trade.deleted' THEN _kind := 'trade'; _terminal_event := true;
    WHEN 'trade.settlement.failed' THEN _kind := 'trade'; _terminal_event := true;
    WHEN 'withdrawal.pending' THEN _kind := 'withdrawal';
    WHEN 'withdrawal.processing' THEN _kind := 'withdrawal';
    WHEN 'withdrawal.completed' THEN _kind := 'withdrawal'; _terminal_event := true;
    WHEN 'withdrawal.reversed' THEN _kind := 'withdrawal'; _terminal_event := true;
    WHEN 'withdrawal.rejected' THEN _kind := 'withdrawal'; _terminal_event := true;
    ELSE _kind := NULL;
  END CASE;

  -- Address-created and unknown/future events are stored for audit only.
  IF _kind IS NULL OR _provider_id IS NULL OR length(_provider_id) NOT BETWEEN 1 AND 160 THEN
    INSERT INTO public.breet_webhook_events(event_id,event_type,event_time,provider_id,source_ip,payload,outcome)
    VALUES (_event_id,_event_type,_event_time,_provider_id,_source_ip,_payload,'untracked');
    RETURN jsonb_build_object('status','stored','outcome','untracked');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(_kind || ':' || _provider_id, 0));
  SELECT * INTO _existing
  FROM public.breet_webhook_transactions
  WHERE transaction_kind = _kind AND provider_id = _provider_id
  FOR UPDATE;

  IF FOUND AND _existing.terminal THEN
    _outcome := 'terminal_ignored';
  ELSIF FOUND AND _event_time <= _existing.last_event_time THEN
    _outcome := 'stale';
  ELSE
    _outcome := 'applied';
  END IF;

  INSERT INTO public.breet_webhook_events(event_id,event_type,event_time,provider_id,source_ip,payload,outcome)
  VALUES (_event_id,_event_type,_event_time,_provider_id,_source_ip,_payload,_outcome);

  IF _outcome = 'applied' THEN
    INSERT INTO public.breet_webhook_transactions(
      transaction_kind,provider_id,last_event_id,last_event_type,last_event_time,terminal,latest_payload,updated_at
    ) VALUES (_kind,_provider_id,_event_id,_event_type,_event_time,_terminal_event,_payload,now())
    ON CONFLICT (transaction_kind,provider_id) DO UPDATE SET
      last_event_id = EXCLUDED.last_event_id,
      last_event_type = EXCLUDED.last_event_type,
      last_event_time = EXCLUDED.last_event_time,
      terminal = EXCLUDED.terminal,
      latest_payload = EXCLUDED.latest_payload,
      updated_at = now();
  END IF;

  RETURN jsonb_build_object('status','stored','outcome',_outcome);
END $$;

REVOKE ALL ON FUNCTION public.admin_sync_breet_crypto_assets(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_breet_webhook_event(text,text,timestamptz,text,inet,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_sync_breet_crypto_assets(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_breet_webhook_event(text,text,timestamptz,text,inet,jsonb) TO service_role;
