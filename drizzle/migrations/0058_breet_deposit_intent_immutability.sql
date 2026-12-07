-- Protect the per-deposit identity and receiving-currency binding from later edits.
CREATE FUNCTION public.guard_breet_deposit_intent_binding()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Breet deposit intents are retained for audit';
  END IF;
  IF OLD.user_id IS DISTINCT FROM NEW.user_id
     OR OLD.account_id IS DISTINCT FROM NEW.account_id
     OR OLD.asset_id IS DISTINCT FROM NEW.asset_id
     OR OLD.crypto_address_id IS DISTINCT FROM NEW.crypto_address_id
     OR OLD.provider_asset_id IS DISTINCT FROM NEW.provider_asset_id
     OR OLD.provider_wallet_id IS DISTINCT FROM NEW.provider_wallet_id
     OR OLD.receiving_currency IS DISTINCT FROM NEW.receiving_currency
     OR OLD.created_at IS DISTINCT FROM NEW.created_at THEN
    RAISE EXCEPTION 'Breet deposit identity and receiving currency are immutable';
  END IF;
  IF OLD.quote_rate IS NOT NULL AND (
       OLD.quote_rate IS DISTINCT FROM NEW.quote_rate
       OR OLD.quote_amount IS DISTINCT FROM NEW.quote_amount
       OR OLD.quote_expires_at IS DISTINCT FROM NEW.quote_expires_at
       OR OLD.payment_fee_snapshot_id IS DISTINCT FROM NEW.payment_fee_snapshot_id
     ) THEN
    RAISE EXCEPTION 'Confirmed Breet deposit quote is immutable';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_breet_deposit_intent_binding
  BEFORE UPDATE OR DELETE ON public.breet_deposit_intents
  FOR EACH ROW EXECUTE FUNCTION public.guard_breet_deposit_intent_binding();
REVOKE ALL ON FUNCTION public.guard_breet_deposit_intent_binding() FROM PUBLIC,anon,authenticated;
