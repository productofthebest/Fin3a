-- NGN vendor settlement foundation for all-or-nothing Split Bills.
-- This migration is additive: legacy internal-wallet split bills keep their existing columns and RPC.

ALTER TABLE public.split_bills
  ADD COLUMN settlement_mode text NOT NULL DEFAULT 'internal_wallet'
    CHECK (settlement_mode IN ('internal_wallet', 'ngn_vendor')),
  ADD COLUMN settlement_status text
    CHECK (settlement_status IS NULL OR settlement_status IN (
      'awaiting_acceptance', 'awaiting_payment', 'funding', 'funded',
      'payout_pending', 'payout_failed', 'completed', 'cancelled'
    ));

ALTER TABLE public.split_bill_participants
  ADD COLUMN acceptance_status text NOT NULL DEFAULT 'pending'
    CHECK (acceptance_status IN ('pending', 'accepted', 'declined')),
  ADD COLUMN accepted_at timestamptz,
  ADD COLUMN payment_authorized_at timestamptz;

-- Public beneficiary metadata only. The full account number is kept separately
-- in an encrypted, service-role-only table.
CREATE TABLE public.split_bill_vendor_beneficiaries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  bill_id uuid NOT NULL UNIQUE REFERENCES public.split_bills(id) ON DELETE CASCADE,
  created_by uuid NOT NULL,
  country_code text NOT NULL DEFAULT 'NG' CHECK (country_code = 'NG'),
  currency text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
  bank_code text NOT NULL,
  bank_name text NOT NULL,
  account_name text NOT NULL,
  account_number_last4 text NOT NULL CHECK (account_number_last4 ~ '^[0-9]{4}$'),
  verification_status text NOT NULL DEFAULT 'pending'
    CHECK (verification_status IN ('pending', 'verified', 'failed')),
  verified_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((verification_status = 'verified') = (verified_at IS NOT NULL))
);
GRANT SELECT ON public.split_bill_vendor_beneficiaries TO authenticated;
GRANT ALL ON public.split_bill_vendor_beneficiaries TO service_role;
ALTER TABLE public.split_bill_vendor_beneficiaries ENABLE ROW LEVEL SECURITY;
CREATE POLICY split_bill_vendor_beneficiary_read
  ON public.split_bill_vendor_beneficiaries FOR SELECT TO authenticated
  USING (
    created_by = auth.uid()
    OR public.is_split_participant(bill_id, auth.uid())
  );

-- Encrypted bank account number. Ciphertext is produced by the server using
-- an application-managed key; authenticated clients have no table privileges.
CREATE TABLE public.split_bill_vendor_bank_secrets (
  beneficiary_id uuid PRIMARY KEY
    REFERENCES public.split_bill_vendor_beneficiaries(id) ON DELETE CASCADE,
  account_number_ciphertext bytea NOT NULL,
  encryption_key_version text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON public.split_bill_vendor_bank_secrets FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.split_bill_vendor_bank_secrets TO service_role;
ALTER TABLE public.split_bill_vendor_bank_secrets ENABLE ROW LEVEL SECURITY;

-- One settlement record per vendor bill. Payout remains disabled until the
-- server-side collection and provider-reconciliation functions are implemented.
CREATE TABLE public.split_bill_settlements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  bill_id uuid NOT NULL UNIQUE REFERENCES public.split_bills(id) ON DELETE RESTRICT,
  currency text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
  expected_amount numeric(20,2) NOT NULL CHECK (expected_amount > 0),
  collected_amount numeric(20,2) NOT NULL DEFAULT 0
    CHECK (collected_amount >= 0 AND collected_amount <= expected_amount),
  status text NOT NULL DEFAULT 'awaiting_acceptance'
    CHECK (status IN (
      'awaiting_acceptance', 'awaiting_payment', 'funding', 'funded',
      'payout_pending', 'payout_failed', 'completed', 'cancelled'
    )),
  payout_reference text UNIQUE,
  provider_transfer_id text UNIQUE,
  payout_attempts integer NOT NULL DEFAULT 0 CHECK (payout_attempts >= 0),
  funded_at timestamptz,
  payout_submitted_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((status IN ('funded','payout_pending','payout_failed','completed')) = (funded_at IS NOT NULL)),
  CHECK ((status = 'completed') = (completed_at IS NOT NULL))
);
GRANT SELECT ON public.split_bill_settlements TO authenticated;
GRANT ALL ON public.split_bill_settlements TO service_role;
ALTER TABLE public.split_bill_settlements ENABLE ROW LEVEL SECURITY;
CREATE POLICY split_bill_settlement_read
  ON public.split_bill_settlements FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.split_bills b
      WHERE b.id = bill_id
        AND (b.creator_id = auth.uid() OR public.is_split_participant(b.id, auth.uid()))
    )
  );

-- Each participant has at most one collection record per bill. Ledger entries
-- are linked here by the later server-side authorisation RPC.
CREATE TABLE public.split_bill_participant_payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  bill_id uuid NOT NULL REFERENCES public.split_bills(id) ON DELETE RESTRICT,
  participant_id uuid NOT NULL REFERENCES public.split_bill_participants(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL,
  amount numeric(20,2) NOT NULL CHECK (amount > 0),
  idempotency_key text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'awaiting_authorisation'
    CHECK (status IN ('awaiting_authorisation','reserved','collected','failed','refunded')),
  ledger_id uuid REFERENCES public.account_ledger(id),
  authorised_at timestamptz,
  collected_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (participant_id),
  CHECK ((status IN ('reserved','collected','failed','refunded')) = (ledger_id IS NOT NULL)),
  CHECK ((status IN ('reserved','collected','failed','refunded')) = (authorised_at IS NOT NULL)),
  CHECK ((status = 'collected') = (collected_at IS NOT NULL))
);
GRANT SELECT ON public.split_bill_participant_payments TO authenticated;
GRANT ALL ON public.split_bill_participant_payments TO service_role;
ALTER TABLE public.split_bill_participant_payments ENABLE ROW LEVEL SECURITY;
CREATE POLICY split_bill_participant_payment_read
  ON public.split_bill_participant_payments FOR SELECT TO authenticated
  USING (
    user_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.split_bills b
      WHERE b.id = bill_id AND b.creator_id = auth.uid()
    )
  );

CREATE INDEX split_bill_vendor_beneficiary_creator_idx
  ON public.split_bill_vendor_beneficiaries (created_by, created_at DESC);
CREATE INDEX split_bill_settlement_status_idx
  ON public.split_bill_settlements (status, updated_at);
CREATE INDEX split_bill_participant_payments_user_idx
  ON public.split_bill_participant_payments (user_id, created_at DESC);

COMMENT ON TABLE public.split_bill_vendor_bank_secrets IS
  'Encrypted NGN vendor account numbers; server-side service-role access only.';
COMMENT ON TABLE public.split_bill_settlements IS
  'All-or-nothing NGN group settlement; no payout until the full expected amount is collected.';
