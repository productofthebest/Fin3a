-- Breet address reconciliation. The server must fetch the wallet by its stored provider ID
-- and validate the returned identity before calling this service-role-only RPC.

CREATE TABLE public.crypto_address_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  crypto_address_id uuid NOT NULL REFERENCES public.crypto_addresses(id),
  user_id uuid NOT NULL,
  asset_id uuid NOT NULL REFERENCES public.crypto_assets(id),
  provider_wallet_id text NOT NULL,
  address text NOT NULL,
  replaced_at timestamptz NOT NULL DEFAULT now(),
  replacement_source text NOT NULL DEFAULT 'breet_verified_lookup'
    CHECK (replacement_source = 'breet_verified_lookup'),
  UNIQUE (crypto_address_id, address)
);

ALTER TABLE public.crypto_address_history ENABLE ROW LEVEL SECURITY;
CREATE POLICY crypto_address_history_owner_read ON public.crypto_address_history
  FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY crypto_address_history_admin_read ON public.crypto_address_history
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));
GRANT SELECT ON public.crypto_address_history TO authenticated;
GRANT ALL ON public.crypto_address_history TO service_role;

CREATE TRIGGER immutable_crypto_address_history
  BEFORE UPDATE OR DELETE ON public.crypto_address_history
  FOR EACH ROW EXECUTE FUNCTION public.reject_financial_history_mutation();

CREATE INDEX crypto_address_history_user_asset_idx
  ON public.crypto_address_history(user_id, asset_id, replaced_at DESC);

CREATE OR REPLACE FUNCTION public.sync_breet_crypto_address(
  _user_id uuid,
  _asset_id uuid,
  _provider_wallet_id text,
  _verified_address text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _current public.crypto_addresses%ROWTYPE;
  _changed boolean := false;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _user_id IS NULL OR _asset_id IS NULL
     OR length(btrim(COALESCE(_provider_wallet_id,''))) < 8
     OR length(_provider_wallet_id) > 120
     OR length(btrim(COALESCE(_verified_address,''))) < 8
     OR length(_verified_address) > 200 THEN
    RAISE EXCEPTION 'Invalid verified Breet wallet';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('breet_address:' || _user_id::text || ':' || _asset_id::text, 0));

  SELECT * INTO _current
  FROM public.crypto_addresses
  WHERE user_id = _user_id AND asset_id = _asset_id
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'Existing Fin3a Breet address not found'; END IF;
  IF _current.provider_wallet_id IS DISTINCT FROM btrim(_provider_wallet_id) THEN
    RAISE EXCEPTION 'Breet wallet identity mismatch; address preserved';
  END IF;

  IF _current.address IS DISTINCT FROM btrim(_verified_address) THEN
    INSERT INTO public.crypto_address_history
      (crypto_address_id,user_id,asset_id,provider_wallet_id,address)
    VALUES (_current.id,_current.user_id,_current.asset_id,_current.provider_wallet_id,_current.address)
    ON CONFLICT (crypto_address_id,address) DO NOTHING;

    UPDATE public.crypto_addresses
    SET address = btrim(_verified_address), status = 'active'
    WHERE id = _current.id;
    _changed := true;
  END IF;

  RETURN jsonb_build_object(
    'status', CASE WHEN _changed THEN 'updated' ELSE 'unchanged' END,
    'address', btrim(_verified_address),
    'history_preserved', _changed
  );
END;
$$;

REVOKE ALL ON FUNCTION public.sync_breet_crypto_address(uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sync_breet_crypto_address(uuid,uuid,text,text) TO service_role;

COMMENT ON TABLE public.crypto_address_history IS
  'Immutable snapshots of prior Breet-issued deposit addresses retained after a verified provider-side address change.';
