-- Correct the first Breet withdrawal foundation using the current provider contract.
-- Additive only: retain 0051 and all existing financial history.
-- This migration does not enable provider calls or payout activation.

-- Breet's current API supports:
-- USDT: ERC20, BSC, SOL, TRC20, TON
-- USDC: ERC20, BSC, SOL, BASE, POLYGON
ALTER TABLE public.breet_stablecoin_withdrawals
  DROP CONSTRAINT IF EXISTS breet_stablecoin_withdrawals_check;\nALTER TABLE public.breet_stablecoin_withdrawals\n  DROP CONSTRAINT IF EXISTS breet_stablecoin_withdrawals_check1;

ALTER TABLE public.breet_stablecoin_withdrawals
  ADD CONSTRAINT breet_stablecoin_withdrawal_network_token_check
  CHECK (
    (token = 'USDT' AND network IN ('ERC20','BSC','SOL','TRC20','TON'))
    OR
    (token = 'USDC' AND network IN ('ERC20','BSC','SOL','BASE','POLYGON'))
  );

-- Persist Breet's fee-bearer policy and all distinct amounts returned by
-- Breet. 'amount' is total debited from Breet balance; 'originalAmount' is
-- requested before fee handling; 'payoutAmount' is received by destination.
ALTER TABLE public.breet_stablecoin_withdrawals
  ADD COLUMN provider_fee_bearer text CHECK (provider_fee_bearer IN ('user','business')),
  ADD COLUMN provider_original_amount numeric(20,2) CHECK (provider_original_amount >= 0),
  ADD COLUMN provider_debited_amount numeric(20,2) CHECK (provider_debited_amount >= 0),
  ADD COLUMN provider_payout_amount numeric(20,2) CHECK (provider_payout_amount >= 0),
  ADD COLUMN provider_crypto_amount numeric(30,12) CHECK (provider_crypto_amount >= 0),
  ADD COLUMN provider_fee_crypto numeric(30,12) CHECK (provider_fee_crypto >= 0);

ALTER TABLE public.breet_provider_events
  ADD COLUMN provider_original_amount numeric(20,2) CHECK (provider_original_amount >= 0),
  ADD COLUMN provider_payout_amount numeric(20,2) CHECK (provider_payout_amount >= 0),
  ADD COLUMN provider_fee_bearer text CHECK (provider_fee_bearer IN ('user','business')),
  ADD COLUMN provider_crypto_amount numeric(30,12) CHECK (provider_crypto_amount >= 0),
  ADD COLUMN provider_fee_crypto numeric(30,12) CHECK (provider_fee_crypto >= 0);

-- Evidence columns may be populated once, but cannot be rewritten afterward.
CREATE OR REPLACE FUNCTION public.breet_withdrawal_terms_immutable()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Withdrawal history cannot be deleted';
  END IF;
  IF (NEW.user_id, NEW.account_id, NEW.idempotency_key, NEW.external_id, NEW.environment,
      NEW.token, NEW.network, NEW.wallet_address, NEW.amount_minor, NEW.fee_rate_bps,
      NEW.fee_minor, NEW.payout_minor, NEW.fee_version_id, NEW.ledger_id, NEW.created_at)
     IS DISTINCT FROM
     (OLD.user_id, OLD.account_id, OLD.idempotency_key, OLD.external_id, OLD.environment,
      OLD.token, OLD.network, OLD.wallet_address, OLD.amount_minor, OLD.fee_rate_bps,
      OLD.fee_minor, OLD.payout_minor, OLD.fee_version_id, OLD.ledger_id, OLD.created_at) THEN
    RAISE EXCEPTION 'Withdrawal terms are immutable';
  END IF;
  IF OLD.provider_withdrawal_id IS NOT NULL
     AND NEW.provider_withdrawal_id IS DISTINCT FROM OLD.provider_withdrawal_id THEN
    RAISE EXCEPTION 'Provider withdrawal id is immutable';
  END IF;
  IF OLD.status IN ('completed','released') AND NEW.status IS DISTINCT FROM OLD.status AND NEW.status <> 'review' THEN
    RAISE EXCEPTION 'Final withdrawal status cannot change';
  END IF;
  IF OLD.provider_fee_bearer IS NOT NULL AND NEW.provider_fee_bearer IS DISTINCT FROM OLD.provider_fee_bearer THEN
    RAISE EXCEPTION 'Provider fee bearer is immutable once recorded';
  END IF;
  IF OLD.provider_original_amount IS NOT NULL AND NEW.provider_original_amount IS DISTINCT FROM OLD.provider_original_amount THEN
    RAISE EXCEPTION 'Provider original amount is immutable once recorded';
  END IF;
  IF OLD.provider_debited_amount IS NOT NULL AND NEW.provider_debited_amount IS DISTINCT FROM OLD.provider_debited_amount THEN
    RAISE EXCEPTION 'Provider debited amount is immutable once recorded';
  END IF;
  IF OLD.provider_payout_amount IS NOT NULL AND NEW.provider_payout_amount IS DISTINCT FROM OLD.provider_payout_amount THEN
    RAISE EXCEPTION 'Provider payout amount is immutable once recorded';
  END IF;
  IF OLD.provider_crypto_amount IS NOT NULL AND NEW.provider_crypto_amount IS DISTINCT FROM OLD.provider_crypto_amount THEN
    RAISE EXCEPTION 'Provider crypto amount is immutable once recorded';
  END IF;
  IF OLD.provider_fee_crypto IS NOT NULL AND NEW.provider_fee_crypto IS DISTINCT FROM OLD.provider_fee_crypto THEN
    RAISE EXCEPTION 'Provider crypto fee is immutable once recorded';
  END IF;
  RETURN NEW;
END $$;

COMMENT ON COLUMN public.breet_stablecoin_withdrawals.provider_original_amount IS 'Breet originalAmount: amount requested before Breet fee handling.';
COMMENT ON COLUMN public.breet_stablecoin_withdrawals.provider_debited_amount IS 'Breet amount: total amount debited from the Breet business balance.';
COMMENT ON COLUMN public.breet_stablecoin_withdrawals.provider_payout_amount IS 'Breet payoutAmount: amount received by the destination wallet.';
COMMENT ON COLUMN public.breet_stablecoin_withdrawals.provider_fee_bearer IS 'Breet meta.feeBearer: user or business; captured from provider evidence, not guessed.';
