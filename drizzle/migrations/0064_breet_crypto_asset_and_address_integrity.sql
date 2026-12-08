-- Breet crypto asset identity and wallet-address integrity.
-- Additive only: preserve existing asset IDs and user addresses.
ALTER TABLE public.crypto_assets
  ADD COLUMN provider_asset_id text,
  ADD COLUMN provider_identifier text,
  ADD COLUMN provider_is_active boolean NOT NULL DEFAULT false;
ALTER TABLE public.crypto_addresses ADD COLUMN provider_wallet_id text;
ALTER TABLE public.crypto_assets
  ADD CONSTRAINT crypto_assets_provider_asset_id_check CHECK (provider_asset_id IS NULL OR length(provider_asset_id) BETWEEN 1 AND 120),
  ADD CONSTRAINT crypto_assets_provider_identifier_check CHECK (provider_identifier IS NULL OR length(provider_identifier) BETWEEN 1 AND 120);
ALTER TABLE public.crypto_addresses
  ADD CONSTRAINT crypto_addresses_provider_wallet_id_check CHECK (provider_wallet_id IS NULL OR length(provider_wallet_id) BETWEEN 8 AND 120);
CREATE UNIQUE INDEX crypto_assets_provider_asset_id_uidx ON public.crypto_assets(provider_asset_id) WHERE provider_asset_id IS NOT NULL;
CREATE UNIQUE INDEX crypto_assets_provider_identifier_uidx ON public.crypto_assets(provider_identifier) WHERE provider_identifier IS NOT NULL;
CREATE UNIQUE INDEX crypto_addresses_provider_wallet_id_uidx ON public.crypto_addresses(provider_wallet_id) WHERE provider_wallet_id IS NOT NULL;

CREATE TABLE public.crypto_address_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  asset_id uuid NOT NULL REFERENCES public.crypto_assets(id) ON DELETE RESTRICT,
  provider_wallet_id text NOT NULL CHECK (length(provider_wallet_id) BETWEEN 8 AND 120),
  address text NOT NULL CHECK (length(address) BETWEEN 8 AND 200),
  replaced_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX crypto_address_history_replaced_idx ON public.crypto_address_history(replaced_at DESC);
CREATE INDEX crypto_address_history_user_asset_idx ON public.crypto_address_history(user_id,asset_id,replaced_at DESC);
ALTER TABLE public.crypto_address_history ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.crypto_address_history TO authenticated,service_role;
GRANT ALL ON public.crypto_address_history TO service_role;
CREATE POLICY crypto_address_history_admin_read ON public.crypto_address_history FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));
CREATE FUNCTION public.crypto_address_history_immutable() RETURNS trigger LANGUAGE plpgsql SET search_path=public AS $$
BEGIN RAISE EXCEPTION 'Crypto address history is immutable'; END; $$;
CREATE TRIGGER crypto_address_history_no_mutation BEFORE UPDATE OR DELETE ON public.crypto_address_history FOR EACH ROW EXECUTE FUNCTION public.crypto_address_history_immutable();
REVOKE ALL ON FUNCTION public.crypto_address_history_immutable() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.admin_sync_breet_crypto_assets(_assets jsonb)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE item jsonb; changed integer:=0; v_id text; v_identifier text; v_name text; v_symbol text; v_network text; v_min numeric; v_provider_active boolean; existing_id uuid;
BEGIN
  PERFORM public.admin_require();
  IF _assets IS NULL OR jsonb_typeof(_assets) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid Breet asset catalogue'; END IF;
  IF jsonb_array_length(_assets)>100 THEN RAISE EXCEPTION 'Breet asset catalogue is too large'; END IF;
  UPDATE public.crypto_assets SET provider_is_active=false WHERE provider_asset_id IS NOT NULL;
  FOR item IN SELECT value FROM jsonb_array_elements(_assets) LOOP
    IF jsonb_typeof(item)<>'object' OR jsonb_typeof(item->'id')<>'string' OR jsonb_typeof(item->'identifier')<>'string'
      OR jsonb_typeof(item->'name')<>'string' OR jsonb_typeof(item->'symbol')<>'string' OR jsonb_typeof(item->'network')<>'string'
      OR jsonb_typeof(item->'minimum')<>'number' OR COALESCE(item->>'id','')='' OR length(item->>'id')>120
      OR COALESCE(item->>'identifier','')='' OR length(item->>'identifier')>120 OR COALESCE(item->>'name','')='' OR length(item->>'name')>120
      OR COALESCE(item->>'symbol','')='' OR length(item->>'symbol')>20 OR COALESCE(item->>'network','')='' OR length(item->>'network')>80
      OR (item ? 'isActive' AND jsonb_typeof(item->'isActive')<>'boolean') THEN RAISE EXCEPTION 'Invalid Breet asset record'; END IF;
    v_id:=item->>'id'; v_identifier:=item->>'identifier'; v_name:=item->>'name'; v_symbol:=item->>'symbol'; v_network:=item->>'network';
    v_min:=(item->>'minimum')::numeric; v_provider_active:=COALESCE((item->>'isActive')::boolean,true);
    IF v_min<0 OR v_min>1000000000000000 THEN RAISE EXCEPTION 'Invalid Breet minimum'; END IF;
    SELECT id INTO existing_id FROM public.crypto_assets
      WHERE provider_asset_id=v_id OR provider_identifier=v_identifier OR (symbol=v_symbol AND network=v_network)
      ORDER BY CASE WHEN provider_asset_id=v_id THEN 0 WHEN provider_identifier=v_identifier THEN 1 ELSE 2 END
      LIMIT 1 FOR UPDATE;
    IF existing_id IS NULL THEN
      INSERT INTO public.crypto_assets(symbol,name,network,min_deposit,provider_asset_id,provider_identifier,provider_is_active)
      VALUES(v_symbol,v_name,v_network,v_min,v_id,v_identifier,v_provider_active);
    ELSE
      IF EXISTS(SELECT 1 FROM public.crypto_assets WHERE id<>existing_id AND (provider_asset_id=v_id OR provider_identifier=v_identifier OR (symbol=v_symbol AND network=v_network))) THEN
        RAISE EXCEPTION 'Conflicting Breet asset identity';
      END IF;
      UPDATE public.crypto_assets SET name=v_name,min_deposit=v_min,provider_asset_id=v_id,provider_identifier=v_identifier,provider_is_active=v_provider_active WHERE id=existing_id;
    END IF;
    changed:=changed+1;
  END LOOP;
  RETURN changed;
END; $$;
REVOKE ALL ON FUNCTION public.admin_sync_breet_crypto_assets(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.admin_sync_breet_crypto_assets(jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_set_crypto_asset_active(_asset_id uuid,_active boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  PERFORM public.admin_require();
  IF _asset_id IS NULL OR _active IS NULL THEN RAISE EXCEPTION 'Invalid asset update'; END IF;
  UPDATE public.crypto_assets SET active=_active WHERE id=_asset_id AND provider_asset_id IS NOT NULL AND (_active=false OR provider_is_active=true);
  IF NOT FOUND THEN RAISE EXCEPTION 'Asset unavailable or not found'; END IF;
END; $$;
REVOKE ALL ON FUNCTION public.admin_set_crypto_asset_active(uuid,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.admin_set_crypto_asset_active(uuid,boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_crypto_address(_user_id uuid,_asset_id uuid,_address text,_provider_wallet_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE a public.crypto_assets; existing public.crypto_addresses;
BEGIN
  IF _user_id IS NULL OR _asset_id IS NULL OR _address IS NULL OR length(_address) NOT BETWEEN 8 AND 200 OR _provider_wallet_id IS NULL OR length(_provider_wallet_id) NOT BETWEEN 8 AND 120 THEN RAISE EXCEPTION 'Invalid crypto address details'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(_user_id::text||':'||_asset_id::text,0));
  SELECT * INTO a FROM public.crypto_assets WHERE id=_asset_id FOR SHARE;
  IF NOT FOUND OR NOT a.active OR NOT a.provider_is_active OR a.provider_asset_id IS NULL THEN RAISE EXCEPTION 'Crypto asset unavailable'; END IF;
  SELECT * INTO existing FROM public.crypto_addresses WHERE user_id=_user_id AND asset_id=_asset_id FOR UPDATE;
  IF FOUND THEN
    IF existing.status='active' AND existing.address=_address AND existing.provider_wallet_id=_provider_wallet_id THEN RETURN jsonb_build_object('status','existing','address',existing.address); END IF;
    RAISE EXCEPTION 'Existing crypto address requires reconciliation; replacement refused';
  END IF;
  INSERT INTO public.crypto_addresses(user_id,asset_id,address,status,provider_wallet_id) VALUES(_user_id,_asset_id,_address,'active',_provider_wallet_id);
  RETURN jsonb_build_object('status','created','address',_address);
END; $$;
REVOKE ALL ON FUNCTION public.create_crypto_address(uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.create_crypto_address(uuid,uuid,text,text) TO service_role;

CREATE OR REPLACE FUNCTION public.sync_breet_crypto_address(_user_id uuid,_asset_id uuid,_provider_wallet_id text,_verified_address text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE current_row public.crypto_addresses;
BEGIN
  IF _user_id IS NULL OR _asset_id IS NULL OR _provider_wallet_id IS NULL OR length(_provider_wallet_id) NOT BETWEEN 8 AND 120 OR _verified_address IS NULL OR length(_verified_address) NOT BETWEEN 8 AND 200 THEN RAISE EXCEPTION 'Invalid verified crypto address'; END IF;
  PERFORM 1 FROM public.crypto_assets WHERE id=_asset_id AND provider_asset_id IS NOT NULL FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Crypto asset provider identity missing'; END IF;
  SELECT * INTO current_row FROM public.crypto_addresses WHERE user_id=_user_id AND asset_id=_asset_id FOR UPDATE;
  IF NOT FOUND OR current_row.status<>'active' OR current_row.provider_wallet_id IS DISTINCT FROM _provider_wallet_id THEN RAISE EXCEPTION 'Crypto wallet identity mismatch'; END IF;
  IF current_row.address=_verified_address THEN RETURN jsonb_build_object('status','unchanged','address',current_row.address); END IF;
  INSERT INTO public.crypto_address_history(user_id,asset_id,provider_wallet_id,address) VALUES(current_row.user_id,current_row.asset_id,current_row.provider_wallet_id,current_row.address);
  UPDATE public.crypto_addresses SET address=_verified_address WHERE id=current_row.id;
  RETURN jsonb_build_object('status','updated','address',_verified_address);
END; $$;
REVOKE ALL ON FUNCTION public.sync_breet_crypto_address(uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sync_breet_crypto_address(uuid,uuid,text,text) TO service_role;
