-- Address reconciliation regression tests. Runs in the same disposable PostgreSQL
-- database after migrations 0051-0060; transaction is rolled back.
BEGIN;
DO $$
DECLARE
  _user uuid := gen_random_uuid();
  _asset uuid;
  _address_id uuid;
  _wallet text := 'wallet-' || gen_random_uuid()::text;
  _old text := '0x' || repeat('a', 40);
  _new text := '0x' || repeat('b', 40);
  _result jsonb;
  _rejected boolean := false;
BEGIN
  INSERT INTO public.crypto_assets(symbol,name,network,min_deposit,active,provider_asset_id,provider_identifier,provider_is_active)
  VALUES ('SYNC','Sync Test','SYNCNET',1,true,'provider-'||gen_random_uuid()::text,'identifier-'||gen_random_uuid()::text,true)
  RETURNING id INTO _asset;

  INSERT INTO public.crypto_addresses(user_id,asset_id,address,provider_wallet_id,status)
  VALUES (_user,_asset,_old,_wallet,'active')
  RETURNING id INTO _address_id;

  PERFORM set_config('request.jwt.claim.role','service_role',true);
  _result := public.sync_breet_crypto_address(_user,_asset,_wallet,_new);
  IF _result->>'status' <> 'updated' OR _result->>'address' <> _new THEN
    RAISE EXCEPTION 'Verified address change was not applied: %',_result;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.crypto_addresses
    WHERE id = _address_id AND address = _new AND provider_wallet_id = _wallet
  ) THEN RAISE EXCEPTION 'Current Fin3a address was not updated'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.crypto_address_history
    WHERE crypto_address_id = _address_id AND address = _old AND provider_wallet_id = _wallet
  ) THEN RAISE EXCEPTION 'Previous deposit address was not preserved'; END IF;

  _result := public.sync_breet_crypto_address(_user,_asset,_wallet,_new);
  IF _result->>'status' <> 'unchanged' THEN RAISE EXCEPTION 'Identical sync was not idempotent'; END IF;

  BEGIN
    PERFORM public.sync_breet_crypto_address(_user,_asset,'different-wallet-'||gen_random_uuid()::text,'0x'||repeat('c',40));
  EXCEPTION WHEN others THEN _rejected := true;
  END;
  IF NOT _rejected THEN RAISE EXCEPTION 'Mismatched provider wallet ID was accepted'; END IF;

  IF (SELECT count(*) FROM public.crypto_address_history WHERE crypto_address_id = _address_id) <> 1 THEN
    RAISE EXCEPTION 'Address history duplicated or mutated on retry';
  END IF;
END $$;
ROLLBACK;
