-- Persist customer-pays NGN/USD swap previews without making them executable.
-- The owner-managed rate is indicative only. No confirmation RPC is granted here.
CREATE TABLE public.currency_swap_quotes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  account_id uuid NOT NULL REFERENCES public.accounts(id),
  idempotency_key uuid NOT NULL,
  from_currency text NOT NULL CHECK (from_currency IN ('NGN','USD')),
  to_currency text NOT NULL CHECK (to_currency IN ('NGN','USD') AND to_currency <> from_currency),
  source_amount numeric(20,2) NOT NULL CHECK (source_amount > 0),
  destination_amount numeric(20,2) NOT NULL CHECK (destination_amount > 0),
  fin3a_markup numeric(20,2) NOT NULL CHECK (fin3a_markup >= 0),
  customer_debit numeric(20,2) NOT NULL CHECK (customer_debit = source_amount + fin3a_markup),
  rate numeric(30,8) NOT NULL CHECK (rate > 0),
  rate_source text NOT NULL CHECK (rate_source = 'owner_managed_indicative'),
  rate_updated_at timestamptz,
  fee_version_id uuid REFERENCES public.fee_versions(id),
  fee_rate_bps integer NOT NULL CHECK (fee_rate_bps BETWEEN 0 AND 10000),
  rate_state text NOT NULL DEFAULT 'indicative' CHECK (rate_state = 'indicative'),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, idempotency_key),
  CHECK (expires_at > created_at)
);
GRANT SELECT ON public.currency_swap_quotes TO authenticated;
GRANT ALL ON public.currency_swap_quotes TO service_role;
ALTER TABLE public.currency_swap_quotes ENABLE ROW LEVEL SECURITY;
CREATE POLICY currency_swap_quote_owner_read ON public.currency_swap_quotes
  FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE INDEX currency_swap_quotes_user_created ON public.currency_swap_quotes(user_id, created_at DESC);

CREATE FUNCTION public.currency_swap_quote_immutable()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'Currency swap quote evidence is immutable';
END $$;
CREATE TRIGGER immutable_currency_swap_quotes
  BEFORE UPDATE OR DELETE ON public.currency_swap_quotes
  FOR EACH ROW EXECUTE FUNCTION public.currency_swap_quote_immutable();

CREATE FUNCTION public.create_indicative_currency_swap_quote(
  _from_currency text,
  _amount numeric,
  _idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  uid uuid := auth.uid();
  acc uuid;
  fx public.fx_settings;
  existing public.currency_swap_quotes;
  fee_row jsonb;
  service_name text;
  bps integer;
  fee_id uuid;
  destination numeric(20,2);
  usd_value numeric(20,2);
  markup numeric(20,2);
  source_amount numeric(20,2);
  quote_row public.currency_swap_quotes;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF _from_currency NOT IN ('NGN','USD') THEN RAISE EXCEPTION 'Unsupported currency'; END IF;
  IF _amount IS NULL OR _amount <= 0 OR _amount > 1000000000 OR round(_amount,2) <> _amount THEN
    RAISE EXCEPTION 'Invalid amount';
  END IF;
  IF _idempotency_key IS NULL THEN RAISE EXCEPTION 'Idempotency key required'; END IF;

  -- Serialize retries using the same per-user idempotency key.
  PERFORM pg_advisory_xact_lock(hashtextextended(uid::text || ':' || _idempotency_key::text, 0));
  SELECT * INTO existing FROM public.currency_swap_quotes
    WHERE user_id = uid AND idempotency_key = _idempotency_key;
  IF FOUND THEN
    IF existing.from_currency <> _from_currency OR existing.source_amount <> _amount THEN
      RETURN jsonb_build_object('status','idempotency_conflict');
    END IF;
    RETURN jsonb_build_object(
      'status', CASE WHEN existing.expires_at <= now() THEN 'expired' ELSE 'quoted' END,
      'quote_id', existing.id, 'from_currency', existing.from_currency,
      'to_currency', existing.to_currency, 'source_amount', existing.source_amount,
      'destination_amount', existing.destination_amount, 'fin3a_markup', existing.fin3a_markup,
      'customer_debit', existing.customer_debit, 'rate', existing.rate,
      'rate_source', existing.rate_source, 'rate_state', existing.rate_state,
      'rate_updated_at', existing.rate_updated_at, 'fee_version_id', existing.fee_version_id, 'fee_rate_bps', existing.fee_rate_bps,
      'expires_at', existing.expires_at
    );
  END IF;

  SELECT id INTO acc FROM public.accounts
    WHERE user_id = uid AND currency = _from_currency;
  IF acc IS NULL THEN RETURN jsonb_build_object('status','account_not_found'); END IF;
  SELECT * INTO fx FROM public.fx_settings WHERE id = true;
  IF fx.ngn_per_usd IS NULL OR fx.ngn_per_usd <= 0 THEN
    RETURN jsonb_build_object('status','rate_unavailable');
  END IF;

  source_amount := _amount::numeric(20,2);
  service_name := CASE WHEN _from_currency = 'NGN' THEN 'ngn_to_usd' ELSE 'usd_to_ngn' END;
  SELECT f INTO fee_row FROM jsonb_array_elements(public.current_fee_schedule()) f
    WHERE f->>'service' = service_name;
  IF fee_row IS NULL THEN RETURN jsonb_build_object('status','fee_unavailable'); END IF;

  IF _from_currency = 'NGN' THEN
    destination := round(source_amount / fx.ngn_per_usd, 2);
    usd_value := destination;
  ELSE
    destination := round(source_amount * fx.ngn_per_usd, 2);
    usd_value := source_amount;
  END IF;
  IF destination <= 0 THEN RETURN jsonb_build_object('status','amount_too_small'); END IF;

  bps := CASE WHEN usd_value >= 5000
    THEN (fee_row->>'high_rate_bps')::integer
    ELSE (fee_row->>'rate_bps')::integer END;
  IF bps < 0 OR bps > 10000 THEN RAISE EXCEPTION 'Invalid fee configuration'; END IF;
  markup := round(source_amount * bps / 10000, 2);
  fee_id := nullif(fee_row->>'id','')::uuid;

  INSERT INTO public.currency_swap_quotes(
    user_id, account_id, idempotency_key, from_currency, to_currency,
    source_amount, destination_amount, fin3a_markup, customer_debit,
    rate, rate_source, rate_updated_at, fee_version_id, fee_rate_bps,
    expires_at
  ) VALUES (
    uid, acc, _idempotency_key, _from_currency,
    CASE WHEN _from_currency = 'NGN' THEN 'USD' ELSE 'NGN' END,
    source_amount, destination, markup, source_amount + markup,
    fx.ngn_per_usd, 'owner_managed_indicative', fx.updated_at, fee_id, bps,
    now() + interval '2 minutes'
  ) RETURNING * INTO quote_row;

  RETURN jsonb_build_object(
    'status','quoted', 'quote_id',quote_row.id,
    'from_currency',quote_row.from_currency, 'to_currency',quote_row.to_currency,
    'source_amount',quote_row.source_amount, 'destination_amount',quote_row.destination_amount,
    'fin3a_markup',quote_row.fin3a_markup, 'customer_debit',quote_row.customer_debit,
    'rate',quote_row.rate, 'rate_source',quote_row.rate_source,
    'rate_state',quote_row.rate_state, 'rate_updated_at',quote_row.rate_updated_at, 'fee_version_id',quote_row.fee_version_id,
    'fee_rate_bps',quote_row.fee_rate_bps, 'expires_at',quote_row.expires_at
  );
END $$;
REVOKE ALL ON FUNCTION public.create_indicative_currency_swap_quote(text,numeric,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_indicative_currency_swap_quote(text,numeric,uuid) TO authenticated;
COMMENT ON TABLE public.currency_swap_quotes IS
  'Immutable, expiring customer-pays NGN/USD quote previews. Owner-managed rates are indicative only and cannot be confirmed or posted to a wallet.';
