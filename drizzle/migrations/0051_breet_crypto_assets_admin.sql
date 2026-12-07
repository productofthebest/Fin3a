-- Breet-backed crypto asset catalog and real, provider-issued deposit addresses.
-- Existing catalogue visibility is preserved; only Breet-synced assets become eligible
-- for crypto deposit address generation (provider_is_active defaults to false).

ALTER TABLE public.crypto_assets
  ADD COLUMN IF NOT EXISTS provider_asset_id text,
  ADD COLUMN IF NOT EXISTS provider_identifier text,
  ADD COLUMN IF NOT EXISTS provider_is_active boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();

ALTER TABLE public.crypto_addresses
  ADD COLUMN IF NOT EXISTS provider_wallet_id text;

CREATE UNIQUE INDEX IF NOT EXISTS crypto_assets_provider_identifier_uidx
  ON public.crypto_assets (provider_identifier)
  WHERE provider_identifier IS NOT NULL;

-- Do not deactivate legacy catalogue rows here. The customer crypto UI filters on
-- both active and provider_is_active, so unmapped assets remain unavailable for deposits
-- without destructively changing their existing admin visibility setting.

-- Never render legacy/unverified address strings as provider-issued deposit addresses.
UPDATE public.crypto_addresses
SET status = 'disabled'
WHERE provider_wallet_id IS NULL;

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
  _count integer := 0;
BEGIN
  PERFORM public.admin_require();
  IF jsonb_typeof(_assets) <> 'array' OR jsonb_array_length(_assets) > 100 THEN
    RAISE EXCEPTION 'Invalid Breet asset catalogue';
  END IF;

  -- A full sync is authoritative: assets omitted by Breet are no longer available.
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
    _provider_active := COALESCE((_item->>'isActive')::boolean, false);

    IF _provider_asset_id IS NULL OR _identifier IS NULL OR _symbol IS NULL OR _name IS NULL OR _network IS NULL OR _minimum IS NULL OR _minimum < 0 THEN
      RAISE EXCEPTION 'Breet returned an invalid asset record';
    END IF;

    SELECT id INTO _existing_id
    FROM public.crypto_assets
    WHERE provider_identifier = _identifier
       OR (symbol = _symbol AND network = _network)
    ORDER BY CASE WHEN provider_identifier = _identifier THEN 0 ELSE 1 END, id
    LIMIT 1;

    IF _existing_id IS NOT NULL THEN
      UPDATE public.crypto_assets
      SET name = _name,
          min_deposit = _minimum,
          active = CASE WHEN provider_identifier IS NULL THEN _provider_active ELSE active END,
          provider_asset_id = _provider_asset_id,
          provider_identifier = _identifier,
          provider_is_active = _provider_active,
          updated_at = now()
      WHERE id = _existing_id;
    ELSE
      INSERT INTO public.crypto_assets
        (symbol, name, network, min_deposit, active, provider_asset_id, provider_identifier, provider_is_active, updated_at)
      VALUES
        (_symbol, _name, _network, _minimum, _provider_active, _provider_asset_id, _identifier, _provider_active, now());
    END IF;
    _count := _count + 1;
  END LOOP;

  INSERT INTO public.admin_audit_log (admin_id, action, detail)
  VALUES (auth.uid(), 'sync_breet_crypto_assets', jsonb_build_object('synced_count', _count));

  RETURN _count;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_set_crypto_asset_active(_asset_id uuid, _active boolean)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _asset public.crypto_assets%ROWTYPE;
BEGIN
  PERFORM public.admin_require();
  SELECT * INTO _asset FROM public.crypto_assets WHERE id = _asset_id FOR UPDATE;
  IF NOT FOUND OR _asset.provider_asset_id IS NULL THEN
    RAISE EXCEPTION 'Breet asset not found';
  END IF;
  IF _active AND NOT _asset.provider_is_active THEN
    RAISE EXCEPTION 'Breet currently marks this asset as unavailable';
  END IF;

  UPDATE public.crypto_assets SET active = _active, updated_at = now() WHERE id = _asset_id;
  INSERT INTO public.admin_audit_log (admin_id, action, detail)
  VALUES (auth.uid(), CASE WHEN _active THEN 'enable_crypto_asset' ELSE 'disable_crypto_asset' END,
    jsonb_build_object('asset_id', _asset_id, 'symbol', _asset.symbol, 'network', _asset.network));
  RETURN true;
END;
$$;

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
  IF _user_id IS NULL THEN RAISE EXCEPTION 'unauthorized'; END IF;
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

  INSERT INTO public.crypto_addresses (user_id, asset_id, address, provider_wallet_id, status)
  VALUES (_user_id, _asset_id, btrim(_address), btrim(_provider_wallet_id), 'active')
  ON CONFLICT (user_id, asset_id) DO UPDATE
    SET address = EXCLUDED.address,
        provider_wallet_id = EXCLUDED.provider_wallet_id,
        status = 'active'
  RETURNING * INTO _result;

  RETURN jsonb_build_object('id', _result.id, 'address', _result.address, 'status', _result.status);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_sync_breet_crypto_assets(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_set_crypto_asset_active(uuid, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_crypto_address(uuid, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_sync_breet_crypto_assets(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_set_crypto_asset_active(uuid, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_crypto_address(uuid, uuid, text, text) TO service_role;
