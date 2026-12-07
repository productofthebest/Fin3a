-- Keep Breet's documented asset metadata without changing wallet, fiat, or ledger flows.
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
    -- The published OpenAPI example omits isActive; a listed asset is treated as available
    -- unless Breet explicitly returns false.
    _provider_active := COALESCE((_item->>'isActive')::boolean, true);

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
  END LOOP;

  INSERT INTO public.admin_audit_log (admin_id, action, detail)
  VALUES (auth.uid(), 'sync_breet_crypto_assets', jsonb_build_object('synced_count', _count));
  RETURN _count;
END;
$$;
