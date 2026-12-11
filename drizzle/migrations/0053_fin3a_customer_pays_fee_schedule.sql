-- Extend the existing immutable admin fee schedule for the approved Fin3a pricing policy.
-- This migration changes configuration capability only; it does not enable provider transfers.

ALTER TABLE public.fee_versions DROP CONSTRAINT IF EXISTS fee_versions_service_check;
ALTER TABLE public.fee_versions
  ADD CONSTRAINT fee_versions_service_check CHECK (service IN (
    'crypto_deposit','crypto_sell','crypto_withdrawal','crypto_swap',
    'ngn_withdrawal','ngn_deposit','crypto_to_ngn','crypto_to_usd',
    'ngn_to_usd','usd_to_ngn','ngn_to_ghs','stablecoin_withdrawal'
  ));

ALTER TABLE public.payment_fee_snapshots DROP CONSTRAINT IF EXISTS payment_fee_snapshots_service_check;
ALTER TABLE public.payment_fee_snapshots
  ADD CONSTRAINT payment_fee_snapshots_service_check CHECK (service IN (
    'crypto_deposit','crypto_sell','crypto_withdrawal','crypto_swap',
    'ngn_withdrawal','ngn_deposit','bill_payment','crypto_to_ngn',
    'crypto_to_usd','ngn_to_usd','usd_to_ngn','ngn_to_ghs',
    'stablecoin_withdrawal'
  ));

ALTER TABLE public.payment_fee_snapshots
  DROP CONSTRAINT IF EXISTS payment_fee_snapshots_crypto_conversion_asset;
ALTER TABLE public.payment_fee_snapshots
  ADD CONSTRAINT payment_fee_snapshots_crypto_conversion_asset CHECK (
    service NOT IN ('crypto_to_ngn','crypto_to_usd','stablecoin_withdrawal')
    OR (asset IN ('USDT','USDC') AND usd_value IS NOT NULL)
  );

CREATE OR REPLACE FUNCTION public.current_fee_schedule()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_agg(jsonb_build_object(
    'service', d.service,
    'id', v.id,
    'rate_bps', coalesce(v.rate_bps,d.rate_bps),
    'high_rate_bps', coalesce(v.high_rate_bps,d.high_rate_bps),
    'threshold_usd', 5000,
    'flat_ngn', coalesce(v.flat_ngn,d.flat_ngn),
    'created_at', v.created_at
  ) ORDER BY d.service)
  FROM (VALUES
    ('crypto_deposit',100,50,0::numeric),
    ('crypto_withdrawal',100,50,0::numeric),
    ('crypto_swap',10,10,0::numeric),
    ('ngn_withdrawal',0,0,50::numeric),
    ('ngn_deposit',0,0,50::numeric),
    ('crypto_to_ngn',0,0,0::numeric),
    ('crypto_to_usd',0,0,0::numeric),
    ('ngn_to_usd',0,0,0::numeric),
    ('usd_to_ngn',0,0,0::numeric),
    ('ngn_to_ghs',0,0,0::numeric),
    ('stablecoin_withdrawal',0,0,0::numeric)
  ) d(service,rate_bps,high_rate_bps,flat_ngn)
  LEFT JOIN LATERAL (
    SELECT * FROM public.fee_versions f
    WHERE f.service = d.service
    ORDER BY created_at DESC,id DESC LIMIT 1
  ) v ON true;
$$;

COMMENT ON FUNCTION public.current_fee_schedule() IS
  'Returns immutable versioned Fin3a fee/markup settings. Provider charges are quoted and recorded separately from Fin3a revenue.';
