-- Additive Breet asset metadata. This migration only extends the isolated crypto catalogue.
ALTER TABLE public.crypto_assets
  ADD COLUMN IF NOT EXISTS provider_icon text,
  ADD COLUMN IF NOT EXISTS provider_tx_link text,
  ADD COLUMN IF NOT EXISTS provider_flag_fee_usd numeric,
  ADD COLUMN IF NOT EXISTS provider_asset_type text,
  ADD COLUMN IF NOT EXISTS provider_is_account_based boolean,
  ADD COLUMN IF NOT EXISTS provider_confirmations integer,
  ADD COLUMN IF NOT EXISTS provider_rates jsonb;

ALTER TABLE public.crypto_assets
  ADD CONSTRAINT crypto_assets_provider_flag_fee_nonnegative
    CHECK (provider_flag_fee_usd IS NULL OR provider_flag_fee_usd >= 0),
  ADD CONSTRAINT crypto_assets_provider_confirmations_nonnegative
    CHECK (provider_confirmations IS NULL OR provider_confirmations >= 0);
