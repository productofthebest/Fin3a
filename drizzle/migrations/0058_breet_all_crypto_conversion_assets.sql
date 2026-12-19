-- Breet's 0.5% conversion fee applies to every crypto asset it supports,
-- not only stablecoins. Keep asset validation at the provider-supported-asset
-- boundary in the application/provider adapter rather than hardcoding USDT/USDC.
-- Stablecoin withdrawals remain strictly limited to USDT/USDC.
ALTER TABLE public.payment_fee_snapshots
  DROP CONSTRAINT IF EXISTS payment_fee_snapshots_crypto_conversion_asset;

ALTER TABLE public.payment_fee_snapshots
  ADD CONSTRAINT payment_fee_snapshots_crypto_conversion_asset CHECK (
    (
      service IN ('crypto_to_ngn','crypto_to_usd')
      AND asset IS NOT NULL
      AND asset ~ '^[A-Z0-9]{2,12}$'
      AND usd_value IS NOT NULL
    )
    OR (
      service = 'stablecoin_withdrawal'
      AND asset IN ('USDT','USDC')
      AND usd_value IS NOT NULL
    )
    OR service NOT IN ('crypto_to_ngn','crypto_to_usd','stablecoin_withdrawal')
  );

COMMENT ON CONSTRAINT payment_fee_snapshots_crypto_conversion_asset
ON public.payment_fee_snapshots IS
  'Crypto conversion snapshots accept provider-supported crypto tickers; stablecoin withdrawals remain limited to USDT/USDC.';
