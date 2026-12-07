-- Store independent Breet transaction lookup evidence; this is not a wallet-credit path.
CREATE TABLE public.breet_transaction_verifications (
  event_id text PRIMARY KEY REFERENCES public.breet_webhook_events(event_id),
  provider_id text NOT NULL,
  result text NOT NULL CHECK (result IN ('provider_verified','provider_rejected','unavailable','invalid_response')),
  provider_status text,
  wallet_credited boolean,
  pass_aml_check boolean,
  currency text,
  amount_credited numeric(20,2),
  amount_received numeric(30,12),
  destination_address text,
  asset text,
  checked_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.breet_transaction_verifications TO authenticated;
GRANT ALL ON public.breet_transaction_verifications TO service_role;
ALTER TABLE public.breet_transaction_verifications ENABLE ROW LEVEL SECURITY;
CREATE POLICY breet_transaction_verifications_admin_read ON public.breet_transaction_verifications
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin'));
CREATE TRIGGER immutable_breet_transaction_verifications
  BEFORE UPDATE OR DELETE ON public.breet_transaction_verifications
  FOR EACH ROW EXECUTE FUNCTION public.reject_financial_history_mutation();

CREATE FUNCTION public.record_breet_transaction_verification(
  _event_id text,
  _provider_id text,
  _result text,
  _provider_status text,
  _wallet_credited boolean,
  _pass_aml_check boolean,
  _currency text,
  _amount_credited numeric,
  _amount_received numeric,
  _destination_address text,
  _asset text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.breet_webhook_events WHERE event_id = _event_id AND provider_id = _provider_id AND event_type = 'trade.completed') THEN
    RAISE EXCEPTION 'Unknown Breet completion event';
  END IF;
  IF _result NOT IN ('provider_verified','provider_rejected','unavailable','invalid_response') THEN
    RAISE EXCEPTION 'Invalid verification result';
  END IF;
  IF _amount_credited IS NOT NULL AND _amount_credited < 0 THEN RAISE EXCEPTION 'Invalid credited amount'; END IF;
  IF _amount_received IS NOT NULL AND _amount_received < 0 THEN RAISE EXCEPTION 'Invalid received amount'; END IF;
  INSERT INTO public.breet_transaction_verifications(
    event_id,provider_id,result,provider_status,wallet_credited,pass_aml_check,currency,
    amount_credited,amount_received,destination_address,asset
  ) VALUES (
    _event_id,_provider_id,_result,_provider_status,_wallet_credited,_pass_aml_check,_currency,
    _amount_credited,_amount_received,_destination_address,_asset
  ) ON CONFLICT (event_id) DO NOTHING;
  RETURN jsonb_build_object('status','recorded');
END $$;
REVOKE ALL ON FUNCTION public.record_breet_transaction_verification(text,text,text,text,boolean,boolean,text,numeric,numeric,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_breet_transaction_verification(text,text,text,text,boolean,boolean,text,numeric,numeric,text,text) TO service_role;

COMMENT ON TABLE public.breet_transaction_verifications IS
  'Independent GET-by-ID Breet verification evidence for completed trade notifications. Provider verification is not Fin3a deposit matching and never credits a wallet.';
