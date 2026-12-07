-- Minimal isolated PostgreSQL fixture for Breet migrations 0051-0059.
-- This is test-only scaffolding, not a production schema bootstrap.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END $$;

CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid
LANGUAGE sql STABLE AS $$
  SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT nullif(current_setting('request.jwt.claim.role', true), '')
$$;

CREATE TABLE public.user_roles (
  user_id uuid NOT NULL,
  role text NOT NULL,
  PRIMARY KEY (user_id, role)
);
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role text)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role)
$$;
CREATE OR REPLACE FUNCTION public.admin_require()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN RAISE EXCEPTION 'admin required'; END IF;
END $$;
CREATE OR REPLACE FUNCTION public.reject_financial_history_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'immutable financial history';
END $$;

CREATE TABLE public.crypto_assets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  symbol text NOT NULL,
  name text NOT NULL,
  network text NOT NULL,
  min_deposit numeric NOT NULL DEFAULT 0,
  active boolean NOT NULL DEFAULT true
);
CREATE TABLE public.crypto_addresses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  asset_id uuid NOT NULL REFERENCES public.crypto_assets(id),
  address text NOT NULL,
  status text NOT NULL DEFAULT 'active',
  UNIQUE (user_id, asset_id)
);

-- Mirror the five legacy production catalogue rows observed during the read-only audit.
INSERT INTO public.crypto_assets (symbol, name, network, min_deposit, active) VALUES
  ('BTC', 'Bitcoin', 'Bitcoin', 0.0001, true),
  ('ETH', 'Ethereum', 'ERC20', 0.01, true),
  ('USDC', 'USD Coin', 'ERC20', 10, true),
  ('USDT', 'Tether', 'ERC20', 10, true),
  ('USDT', 'Tether', 'TRC20', 1, true);

CREATE TABLE public.accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid()
);
CREATE TABLE public.payment_fee_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid()
);
CREATE TABLE public.account_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid()
);
CREATE TABLE public.admin_audit_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  admin_id uuid,
  action text NOT NULL,
  detail jsonb NOT NULL DEFAULT '{}'::jsonb
);

INSERT INTO public.user_roles(user_id, role)
VALUES ('00000000-0000-4000-8000-000000000001', 'admin');
