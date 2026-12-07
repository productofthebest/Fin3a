-- Breet webhook evidence and per-deposit settlement binding.
-- This migration deliberately creates no wallet-credit path.

CREATE TABLE public.breet_webhook_events (
  event_id text PRIMARY KEY,
  event_type text NOT NULL,
  event_time timestamptz NOT NULL,
  provider_id text,
  source_ip inet NOT NULL,
  payload jsonb NOT NULL,
  outcome text NOT NULL CHECK (outcome IN ('applied','stale','terminal_ignored','untracked')),
  received_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.breet_webhook_events TO authenticated;
GRANT ALL ON public.breet_webhook_events TO service_role;
ALTER TABLE public.breet_webhook_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY breet_webhook_events_admin_read ON public.breet_webhook_events
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));
CREATE TRIGGER immutable_breet_webhook_events
  BEFORE UPDATE OR DELETE ON public.breet_webhook_events
  FOR EACH ROW EXECUTE FUNCTION public.reject_financial_history_mutation();
CREATE INDEX breet_webhook_events_received_idx
  ON public.breet_webhook_events(received_at DESC);

CREATE TABLE public.breet_webhook_transactions (
  transaction_kind text NOT NULL CHECK (transaction_kind IN ('trade','withdrawal')),
  provider_id text NOT NULL,
  last_event_id text NOT NULL REFERENCES public.breet_webhook_events(event_id),
  last_event_type text NOT NULL,
  last_event_time timestamptz NOT NULL,
  terminal boolean NOT NULL DEFAULT false,
  latest_payload jsonb NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (transaction_kind, provider_id)
);
GRANT SELECT ON public.breet_webhook_transactions TO authenticated;
GRANT ALL ON public.breet_webhook_transactions TO service_role;
ALTER TABLE public.breet_webhook_transactions ENABLE ROW LEVEL SECURITY;
CREATE POLICY breet_webhook_transactions_admin_read ON public.breet_webhook_transactions
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));

CREATE FUNCTION public.record_breet_webhook_event(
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

-- A deposit intent permanently binds one deposit to one account currency.
-- Quotes are nullable because no Breet quote endpoint/contract has been supplied;
-- awaiting_quote intents cannot be shown as deposit instructions or credited.
CREATE TABLE public.breet_deposit_intents (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  account_id uuid NOT NULL REFERENCES public.accounts(id),
  asset_id uuid NOT NULL REFERENCES public.crypto_assets(id),
  crypto_address_id uuid NOT NULL REFERENCES public.crypto_addresses(id),
  provider_asset_id text NOT NULL,
  provider_wallet_id text NOT NULL,
  receiving_currency text NOT NULL CHECK (receiving_currency IN ('NGN','USD')),
  status text NOT NULL DEFAULT 'awaiting_quote'
    CHECK (status IN ('awaiting_quote','awaiting_deposit','review','completed','cancelled','expired')),
  quote_rate numeric(30,12),
  quote_amount numeric(20,2),
  quote_expires_at timestamptz,
  payment_fee_snapshot_id uuid REFERENCES public.payment_fee_snapshots(id),
  provider_transaction_id text UNIQUE,
  blockchain_hash text,
  amount_received numeric(30,12),
  amount_credited numeric(20,2),
  verified_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((quote_rate IS NULL AND quote_amount IS NULL AND quote_expires_at IS NULL)
      OR (quote_rate > 0 AND quote_amount > 0 AND quote_expires_at IS NOT NULL)),
  CHECK (amount_received IS NULL OR amount_received > 0),
  CHECK (amount_credited IS NULL OR amount_credited > 0)
);
GRANT SELECT ON public.breet_deposit_intents TO authenticated;
GRANT ALL ON public.breet_deposit_intents TO service_role;
ALTER TABLE public.breet_deposit_intents ENABLE ROW LEVEL SECURITY;
CREATE POLICY breet_deposit_intents_owner_read ON public.breet_deposit_intents
  FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY breet_deposit_intents_admin_read ON public.breet_deposit_intents
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));
CREATE UNIQUE INDEX breet_one_open_intent_per_address
  ON public.breet_deposit_intents(crypto_address_id)
  WHERE status IN ('awaiting_quote','awaiting_deposit','review');
CREATE INDEX breet_deposit_intents_user_created
  ON public.breet_deposit_intents(user_id,created_at DESC);
COMMENT ON TABLE public.breet_webhook_events IS
  'Authenticated Breet webhook delivery evidence. Append-only. No event in this table credits a wallet.';
COMMENT ON TABLE public.breet_webhook_transactions IS
  'Latest monotonic Breet event state for reconciliation only. Terminal provider states never regress.';
COMMENT ON TABLE public.breet_deposit_intents IS
  'Per-deposit immutable destination-currency binding. No quote or crediting is enabled until a documented provider quote and verified settlement flow exists.';
