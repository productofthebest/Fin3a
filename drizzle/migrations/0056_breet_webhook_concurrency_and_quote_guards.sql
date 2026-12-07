-- Tighten quote completeness and serialize concurrent first deliveries per Breet transaction.
ALTER TABLE public.breet_deposit_intents
  DROP CONSTRAINT IF EXISTS breet_deposit_intents_check;
ALTER TABLE public.breet_deposit_intents
  ADD CONSTRAINT breet_deposit_intents_quote_complete_check CHECK (
    (quote_rate IS NULL AND quote_amount IS NULL AND quote_expires_at IS NULL)
    OR
    (quote_rate IS NOT NULL AND quote_rate > 0
      AND quote_amount IS NOT NULL AND quote_amount > 0
      AND quote_expires_at IS NOT NULL)
  );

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
  IF EXISTS (SELECT 1 FROM public.breet_webhook_events WHERE event_id = _event_id) THEN
    RETURN jsonb_build_object('status','duplicate');
  END IF;

  IF _event_type LIKE 'trade.%' AND _event_type <> 'trade.address.created' THEN
    _kind := 'trade';
    _terminal_event := _event_type IN ('trade.completed','trade.deleted','trade.settlement.failed');
  ELSIF _event_type LIKE 'withdrawal.%' THEN
    _kind := 'withdrawal';
    _terminal_event := _event_type IN ('withdrawal.completed','withdrawal.reversed','withdrawal.rejected');
  END IF;

  IF _kind IS NULL OR _provider_id IS NULL OR length(_provider_id) NOT BETWEEN 1 AND 160 THEN
    INSERT INTO public.breet_webhook_events(event_id,event_type,event_time,provider_id,source_ip,payload,outcome)
    VALUES (_event_id,_event_type,_event_time,_provider_id,_source_ip,_payload,'untracked');
    RETURN jsonb_build_object('status','stored','outcome','untracked');
  END IF;

  -- Serialize even the first insert, where SELECT FOR UPDATE has no row to lock.
  PERFORM pg_advisory_xact_lock(hashtextextended(_kind || ':' || _provider_id,0));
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
REVOKE ALL ON FUNCTION public.record_breet_webhook_event(text,text,timestamptz,text,inet,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_breet_webhook_event(text,text,timestamptz,text,inet,jsonb) TO service_role;
