CREATE TABLE public.breet_stablecoin_withdrawals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  account_id uuid NOT NULL REFERENCES public.accounts(id),
  idempotency_key uuid NOT NULL,
  external_id text NOT NULL UNIQUE CHECK (external_id ~ '^F3C-[0-9a-f-]{36}$'),
  environment text NOT NULL CHECK (environment IN ('sandbox','production')),
  token text NOT NULL CHECK (token IN ('USDT','USDC')),
  network text NOT NULL CHECK (network IN ('ERC20','BSC','SOL','TRC20','TON','BASE','POLYGON')),
  wallet_address text NOT NULL CHECK (length(wallet_address) BETWEEN 20 AND 120),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  fee_rate_bps integer NOT NULL CHECK (fee_rate_bps BETWEEN 0 AND 10000),
  fee_minor bigint NOT NULL CHECK (fee_minor >= 0),
  payout_minor bigint NOT NULL CHECK (payout_minor > 0 AND payout_minor = amount_minor - fee_minor),
  fee_version_id uuid REFERENCES public.fee_versions(id),
  ledger_id uuid NOT NULL REFERENCES public.account_ledger(id),
  status text NOT NULL DEFAULT 'reserved' CHECK (status IN ('reserved','submitted','pending','processing','completed','released','unknown','review')),
  provider_withdrawal_id text UNIQUE,
  provider_fee numeric(20,2),
  tx_hash text,
  last_event_time timestamptz,
  review_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, idempotency_key),
  CHECK (NOT (token = 'USDT' AND network IN ('BASE','POLYGON'))),
  CHECK (NOT (token = 'USDC' AND network IN ('TRC20','TON')))
);
GRANT SELECT ON public.breet_stablecoin_withdrawals TO authenticated;
GRANT ALL ON public.breet_stablecoin_withdrawals TO service_role;
ALTER TABLE public.breet_stablecoin_withdrawals ENABLE ROW LEVEL SECURITY;
CREATE POLICY breet_withdrawal_owner_read ON public.breet_stablecoin_withdrawals FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY breet_withdrawal_admin_read ON public.breet_stablecoin_withdrawals FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));
CREATE INDEX breet_withdrawals_user ON public.breet_stablecoin_withdrawals(user_id, created_at DESC);
CREATE INDEX breet_withdrawals_open ON public.breet_stablecoin_withdrawals(status) WHERE status IN ('submitted','pending','processing','unknown');

CREATE FUNCTION public.breet_withdrawal_terms_immutable() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'Withdrawal history cannot be deleted'; END IF;
  IF (NEW.user_id, NEW.account_id, NEW.idempotency_key, NEW.external_id, NEW.environment, NEW.token, NEW.network, NEW.wallet_address, NEW.amount_minor, NEW.fee_rate_bps, NEW.fee_minor, NEW.payout_minor, NEW.fee_version_id, NEW.ledger_id, NEW.created_at)
     IS DISTINCT FROM (OLD.user_id, OLD.account_id, OLD.idempotency_key, OLD.external_id, OLD.environment, OLD.token, OLD.network, OLD.wallet_address, OLD.amount_minor, OLD.fee_rate_bps, OLD.fee_minor, OLD.payout_minor, OLD.fee_version_id, OLD.ledger_id, OLD.created_at) THEN
    RAISE EXCEPTION 'Withdrawal terms are immutable';
  END IF;
  IF OLD.provider_withdrawal_id IS NOT NULL AND NEW.provider_withdrawal_id IS DISTINCT FROM OLD.provider_withdrawal_id THEN
    RAISE EXCEPTION 'Provider withdrawal id is immutable';
  END IF;
  IF OLD.status IN ('completed','released') AND NEW.status IS DISTINCT FROM OLD.status AND NEW.status <> 'review' THEN
    RAISE EXCEPTION 'Final withdrawal status cannot change';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER breet_withdrawal_terms_immutable BEFORE UPDATE OR DELETE ON public.breet_stablecoin_withdrawals
  FOR EACH ROW EXECUTE FUNCTION public.breet_withdrawal_terms_immutable();

CREATE TABLE public.breet_provider_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  event_key text NOT NULL UNIQUE,
  source text NOT NULL CHECK (source IN ('webhook','poll','submit')),
  withdrawal_id uuid REFERENCES public.breet_stablecoin_withdrawals(id),
  provider_withdrawal_id text,
  provider_status text NOT NULL,
  amount numeric(20,2),
  currency text,
  fee numeric(20,2),
  tx_hash text,
  event_time timestamptz,
  outcome text NOT NULL,
  verified_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON public.breet_provider_events TO service_role;
ALTER TABLE public.breet_provider_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY breet_provider_events_admin_read ON public.breet_provider_events FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));
GRANT SELECT ON public.breet_provider_events TO authenticated;
CREATE FUNCTION public.breet_events_append_only() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN RAISE EXCEPTION 'Provider evidence is append-only'; END $$;
CREATE TRIGGER breet_events_append_only BEFORE UPDATE OR DELETE ON public.breet_provider_events
  FOR EACH ROW EXECUTE FUNCTION public.breet_events_append_only();

-- Database-level activation gate. Changing it requires a new reviewed migration.
CREATE FUNCTION public.breet_payouts_live_enabled() RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT false $$;
REVOKE ALL ON FUNCTION public.breet_payouts_live_enabled() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.breet_payouts_live_enabled() TO service_role;

CREATE FUNCTION public.reserve_breet_withdrawal(_user_id uuid, _idempotency_key uuid, _amount_minor bigint, _token text, _network text, _wallet_address text, _environment text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE acc uuid; existing public.breet_stablecoin_withdrawals; fee_row jsonb; bps integer; fee_id uuid; fee bigint; spendable numeric; lid uuid; ref text; amt numeric(20,2);
BEGIN
  IF NOT public.breet_payouts_live_enabled() THEN RETURN jsonb_build_object('status','disabled'); END IF;
  IF public.account_blocked(_user_id) THEN RETURN jsonb_build_object('status','blocked'); END IF;
  SELECT id INTO acc FROM public.accounts WHERE user_id = _user_id AND currency = 'USD' FOR UPDATE;
  IF acc IS NULL THEN RETURN jsonb_build_object('status','no_account'); END IF;
  -- The wallet row lock serializes same-key and cross-key requests for this user.
  SELECT * INTO existing FROM public.breet_stablecoin_withdrawals WHERE user_id = _user_id AND idempotency_key = _idempotency_key;
  IF FOUND THEN
    IF (existing.amount_minor, existing.token, existing.network, existing.wallet_address) IS DISTINCT FROM (_amount_minor, _token, _network, _wallet_address) THEN
      RETURN jsonb_build_object('status','idempotency_conflict');
    END IF;
    RETURN jsonb_build_object('status','existing','id',existing.id,'external_id',existing.external_id,'state',existing.status,'payout_minor',existing.payout_minor);
  END IF;
  IF _amount_minor < 100 OR _amount_minor > 100000000 THEN RETURN jsonb_build_object('status','invalid_amount'); END IF;
  SELECT f INTO fee_row FROM jsonb_array_elements(public.current_fee_schedule()) f WHERE f->>'service' = 'crypto_withdrawal';
  IF fee_row IS NULL THEN RETURN jsonb_build_object('status','unavailable'); END IF;
  bps := CASE WHEN _amount_minor >= 500000 THEN (fee_row->>'high_rate_bps')::int ELSE (fee_row->>'rate_bps')::int END;
  fee_id := nullif(fee_row->>'id','')::uuid;
  fee := ceil(_amount_minor::numeric * bps / 10000)::bigint;
  IF _amount_minor - fee <= 0 THEN RETURN jsonb_build_object('status','invalid_amount'); END IF;
  amt := _amount_minor::numeric / 100;
  SELECT coalesce(sum(CASE WHEN kind IN ('deposit','transfer_in','swap_in') THEN amount ELSE -amount END),0) INTO spendable
    FROM public.account_ledger WHERE account_id = acc AND status IN ('completed','pending')
    AND NOT (status = 'pending' AND kind IN ('deposit','transfer_in','swap_in'));
  IF spendable < amt THEN RETURN jsonb_build_object('status','insufficient'); END IF;
  ref := 'F3C-' || gen_random_uuid()::text;
  INSERT INTO public.account_ledger(user_id, account_id, kind, status, amount, currency, reference, provider, provider_ref)
  VALUES (_user_id, acc, 'withdrawal', 'pending', amt, 'USD', _token || ' withdrawal (' || _network || ')', 'breet_withdrawal', ref) RETURNING id INTO lid;
  INSERT INTO public.breet_stablecoin_withdrawals(user_id, account_id, idempotency_key, external_id, environment, token, network, wallet_address, amount_minor, fee_rate_bps, fee_minor, payout_minor, fee_version_id, ledger_id)
  VALUES (_user_id, acc, _idempotency_key, ref, _environment, _token, _network, _wallet_address, _amount_minor, bps, fee, _amount_minor - fee, fee_id, lid)
  RETURNING * INTO existing;
  RETURN jsonb_build_object('status','reserved','id',existing.id,'external_id',ref,'state','reserved','payout_minor',existing.payout_minor);
END $$;
REVOKE ALL ON FUNCTION public.reserve_breet_withdrawal(uuid,uuid,bigint,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_breet_withdrawal(uuid,uuid,bigint,text,text,text,text) TO service_role;

-- Records submission outcome. Only moves a reserved row; never touches the ledger except releasing a definitive rejection.
CREATE FUNCTION public.mark_breet_withdrawal_submission(_external_id text, _outcome text, _provider_id text, _reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE w public.breet_stablecoin_withdrawals;
BEGIN
  SELECT * INTO w FROM public.breet_stablecoin_withdrawals WHERE external_id = _external_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status','not_found'); END IF;
  IF w.status <> 'reserved' THEN RETURN jsonb_build_object('status', w.status); END IF;
  IF _outcome = 'accepted' THEN
    UPDATE public.breet_stablecoin_withdrawals SET status = 'submitted', provider_withdrawal_id = _provider_id, updated_at = now() WHERE id = w.id;
    RETURN jsonb_build_object('status','submitted');
  ELSIF _outcome = 'unknown' THEN
    UPDATE public.breet_stablecoin_withdrawals SET status = 'unknown', review_reason = left(_reason,200), updated_at = now() WHERE id = w.id;
    RETURN jsonb_build_object('status','unknown');
  ELSIF _outcome = 'rejected' THEN
    UPDATE public.account_ledger SET status = 'failed', updated_at = now() WHERE id = w.ledger_id AND status = 'pending';
    UPDATE public.breet_stablecoin_withdrawals SET status = 'released', review_reason = left(_reason,200), updated_at = now() WHERE id = w.id;
    RETURN jsonb_build_object('status','released');
  END IF;
  RAISE EXCEPTION 'Invalid submission outcome';
END $$;
REVOKE ALL ON FUNCTION public.mark_breet_withdrawal_submission(text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_breet_withdrawal_submission(text,text,text,text) TO service_role;

-- Applies independently re-fetched provider evidence exactly once.
CREATE FUNCTION public.apply_breet_withdrawal_evidence(_external_id text, _provider_id text, _provider_status text, _amount numeric, _currency text, _fee numeric, _tx_hash text, _wallet_address text, _token text, _network text, _event_key text, _event_time timestamptz, _source text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE w public.breet_stablecoin_withdrawals; inserted uuid; mismatch text; sid uuid; payout numeric(20,2); pfee numeric(20,2) := coalesce(_fee,0);
BEGIN
  SELECT * INTO w FROM public.breet_stablecoin_withdrawals WHERE external_id = _external_id FOR UPDATE;
  IF NOT FOUND THEN
    INSERT INTO public.breet_provider_events(event_key, source, provider_withdrawal_id, provider_status, amount, currency, fee, tx_hash, event_time, outcome)
    VALUES (_event_key, _source, _provider_id, _provider_status, _amount, _currency, _fee, _tx_hash, _event_time, 'unmatched') ON CONFLICT (event_key) DO NOTHING;
    RETURN jsonb_build_object('status','not_found');
  END IF;
  payout := w.payout_minor::numeric / 100;
  IF _provider_status NOT IN ('pending','processing','completed','reversed','rejected') THEN mismatch := 'unrecognised provider status';
  ELSIF w.provider_withdrawal_id IS NOT NULL AND _provider_id IS DISTINCT FROM w.provider_withdrawal_id THEN mismatch := 'provider id mismatch';
  ELSIF lower(coalesce(_currency,'')) <> 'usd' THEN mismatch := 'currency mismatch';
  ELSIF round(coalesce(_amount,-1),2) <> payout THEN mismatch := 'amount mismatch';
  ELSIF _wallet_address IS DISTINCT FROM w.wallet_address OR upper(coalesce(_token,'')) <> w.token OR upper(coalesce(_network,'')) <> w.network THEN mismatch := 'destination mismatch';
  ELSIF pfee < 0 THEN mismatch := 'invalid fee';
  END IF;
  INSERT INTO public.breet_provider_events(event_key, source, withdrawal_id, provider_withdrawal_id, provider_status, amount, currency, fee, tx_hash, event_time, outcome)
  VALUES (_event_key, _source, w.id, _provider_id, _provider_status, _amount, _currency, _fee, _tx_hash, _event_time, coalesce('review: ' || mismatch, 'applied'))
  ON CONFLICT (event_key) DO NOTHING RETURNING id INTO inserted;
  IF inserted IS NULL THEN RETURN jsonb_build_object('status','duplicate','state',w.status); END IF;
  IF mismatch IS NOT NULL THEN
    IF w.status NOT IN ('completed','released') THEN
      UPDATE public.breet_stablecoin_withdrawals SET status = 'review', review_reason = mismatch, updated_at = now() WHERE id = w.id;
    END IF;
    RETURN jsonb_build_object('status','review','reason',mismatch);
  END IF;
  IF w.status IN ('completed','released') THEN
    IF (w.status = 'completed' AND _provider_status <> 'completed') OR (w.status = 'released' AND _provider_status NOT IN ('reversed','rejected')) THEN
      UPDATE public.breet_stablecoin_withdrawals SET status = 'review', review_reason = 'provider changed a final outcome to ' || _provider_status, updated_at = now() WHERE id = w.id;
      RETURN jsonb_build_object('status','review');
    END IF;
    RETURN jsonb_build_object('status', w.status);
  END IF;
  IF w.status = 'review' THEN RETURN jsonb_build_object('status','review'); END IF;
  IF _provider_status IN ('pending','processing') THEN
    IF w.last_event_time IS NOT NULL AND _event_time IS NOT NULL AND _event_time < w.last_event_time THEN
      RETURN jsonb_build_object('status','stale','state',w.status);
    END IF;
    UPDATE public.breet_stablecoin_withdrawals SET status = _provider_status, provider_withdrawal_id = coalesce(w.provider_withdrawal_id,_provider_id),
      last_event_time = greatest(w.last_event_time,_event_time), updated_at = now() WHERE id = w.id;
    RETURN jsonb_build_object('status',_provider_status);
  ELSIF _provider_status = 'completed' THEN
    UPDATE public.account_ledger SET status = 'completed', updated_at = now() WHERE id = w.ledger_id AND status = 'pending';
    INSERT INTO public.payment_fee_snapshots(user_id, account_id, ledger_id, service, asset, network, currency, original_amount, quoted_payout, usd_value, rate_state, fee_version_id, fee_rate_bps, fin3a_fee, provider_charge, network_charge, final_amount, commission_included, provider, provider_reference, blockchain_hash, idempotency_key, verified_provider_charge)
    VALUES (w.user_id, w.account_id, w.ledger_id, 'crypto_withdrawal', w.token, w.network, 'USD', w.amount_minor::numeric/100, w.amount_minor::numeric/100, w.amount_minor::numeric/100, 'confirmed', w.fee_version_id, w.fee_rate_bps, w.fee_minor::numeric/100, 0, 0, payout, false, 'breet', coalesce(_provider_id, w.provider_withdrawal_id, w.external_id), _tx_hash, 'breet_withdrawal:' || w.external_id, pfee)
    RETURNING id INTO sid;
    IF w.fee_minor > 0 THEN
      INSERT INTO public.revenue_events(snapshot_id, event_kind, fin3a_fee, provider_event_reference, verified_at, occurred_at)
      VALUES (sid, 'earned', w.fee_minor::numeric/100, 'breet_withdrawal:' || coalesce(_provider_id, w.provider_withdrawal_id, w.external_id), now(), now());
    END IF;
    UPDATE public.breet_stablecoin_withdrawals SET status = 'completed', provider_withdrawal_id = coalesce(w.provider_withdrawal_id,_provider_id), provider_fee = _fee, tx_hash = _tx_hash,
      last_event_time = greatest(w.last_event_time,_event_time), updated_at = now() WHERE id = w.id;
    RETURN jsonb_build_object('status','completed');
  ELSE
    UPDATE public.account_ledger SET status = 'failed', updated_at = now() WHERE id = w.ledger_id AND status = 'pending';
    UPDATE public.breet_stablecoin_withdrawals SET status = 'released', provider_withdrawal_id = coalesce(w.provider_withdrawal_id,_provider_id), review_reason = 'provider ' || _provider_status,
      last_event_time = greatest(w.last_event_time,_event_time), updated_at = now() WHERE id = w.id;
    RETURN jsonb_build_object('status','released');
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.apply_breet_withdrawal_evidence(text,text,text,numeric,text,numeric,text,text,text,text,text,timestamptz,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_breet_withdrawal_evidence(text,text,text,numeric,text,numeric,text,text,text,text,text,timestamptz,text) TO service_role;

CREATE OR REPLACE FUNCTION public.consume_rate_limit(_bucket text, _limit integer, _window_seconds integer)
 RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE _uid uuid := auth.uid(); _start timestamptz; _ok integer;
BEGIN
  IF _uid IS NULL THEN RETURN false; END IF;
  IF _bucket NOT IN (
    'recipient_lookup',
    'internal_transfer',
    'qr_request_create',
    'qr_resolve',
    'qr_pay',
    'qr_scan_log',
    'ngn_topup',
    'international_payout_preflight',
    'breet_withdrawal'
  ) OR _limit < 1 OR _limit > 500 OR _window_seconds < 60 OR _window_seconds > 86400 THEN
    RAISE EXCEPTION 'invalid rate limit request';
  END IF;
  _start := to_timestamp(floor(extract(epoch FROM now()) / _window_seconds) * _window_seconds);
  INSERT INTO public.rate_limit_counters AS c (user_id, bucket, window_start, used)
  VALUES (_uid, _bucket, _start, 1)
  ON CONFLICT (user_id, bucket, window_start)
  DO UPDATE SET used = c.used + 1 WHERE c.used < _limit
  RETURNING 1 INTO _ok;
  RETURN _ok IS NOT NULL;
END;
$function$;