-- Allow internal Share Payment and Split Bill transfers in any supported ISO currency.
-- Existing bills and transfers keep their stored currency unchanged.
ALTER TABLE public.internal_transfers DROP CONSTRAINT IF EXISTS internal_transfers_currency_check;
ALTER TABLE public.split_bills DROP CONSTRAINT IF EXISTS split_bills_currency_check;
ALTER TABLE public.internal_transfers
  ADD CONSTRAINT internal_transfers_currency_check CHECK (currency ~ '^[A-Z]{3}$');
ALTER TABLE public.split_bills
  ADD CONSTRAINT split_bills_currency_check CHECK (currency ~ '^[A-Z]{3}$');
