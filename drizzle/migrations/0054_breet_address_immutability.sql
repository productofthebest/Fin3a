-- Make Breet-issued deposit addresses immutable per user and asset.
-- Retries may return the same provider wallet; conflicting replacements must never overwrite it.
CREATE OR REPLACE FUNCTION public.create_crypto_address(
  _user_id uuid,
  _asset_id uuid,
  _address text,
  _provider_wallet_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _result public.crypto_addresses%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _user_id IS NULL OR _asset_id IS NULL THEN RAISE EXCEPTION 'unauthorized'; END IF;
  IF length(btrim(COALESCE(_address, ''))) < 8 OR length(_address) > 200
     OR length(btrim(COALESCE(_provider_wallet_id, ''))) < 8 OR length(_provider_wallet_id) > 120 THEN
    RAISE EXCEPTION 'Invalid provider wallet response';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.crypto_assets
    WHERE id = _asset_id AND active = true AND provider_is_active = true AND provider_asset_id IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Crypto asset is not enabled';
  END IF;

  -- Fast path: preserve the permanent provider address if it already exists.
  SELECT * INTO _result
  FROM public.crypto_addresses
  WHERE user_id = _user_id AND asset_id = _asset_id
  FOR UPDATE;

  IF FOUND THEN
    IF _result.provider_wallet_id IS DISTINCT FROM btrim(_provider_wallet_id)
       OR _result.address IS DISTINCT FROM btrim(_address) THEN
      RAISE EXCEPTION 'Conflicting provider wallet; existing address preserved';
    END IF;
    IF _result.status <> 'active' THEN
      UPDATE public.crypto_addresses
      SET status = 'active'
      WHERE id = _result.id
      RETURNING * INTO _result;
    END IF;
    RETURN jsonb_build_object('id', _result.id, 'address', _result.address, 'status', _result.status);
  END IF;

  INSERT INTO public.crypto_addresses (user_id, asset_id, address, provider_wallet_id, status)
  VALUES (_user_id, _asset_id, btrim(_address), btrim(_provider_wallet_id), 'active')
  ON CONFLICT (user_id, asset_id) DO NOTHING
  RETURNING * INTO _result;

  -- A concurrent request may have inserted first. Read and compare; never overwrite.
  IF NOT FOUND THEN
    SELECT * INTO _result
    FROM public.crypto_addresses
    WHERE user_id = _user_id AND asset_id = _asset_id
    FOR UPDATE;
    IF NOT FOUND OR _result.provider_wallet_id IS DISTINCT FROM btrim(_provider_wallet_id)
       OR _result.address IS DISTINCT FROM btrim(_address) THEN
      RAISE EXCEPTION 'Conflicting provider wallet; existing address preserved';
    END IF;
    IF _result.status <> 'active' THEN
      UPDATE public.crypto_addresses SET status = 'active'
      WHERE id = _result.id
      RETURNING * INTO _result;
    END IF;
  END IF;

  RETURN jsonb_build_object('id', _result.id, 'address', _result.address, 'status', _result.status);
END;
$$;

REVOKE ALL ON FUNCTION public.create_crypto_address(uuid, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_crypto_address(uuid, uuid, text, text) TO service_role;
