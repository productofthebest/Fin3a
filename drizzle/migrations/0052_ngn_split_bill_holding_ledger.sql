-- Dedicated NGN Split Bill holding records and immutable settlement journal.
-- This migration creates accounting structures only. It does not reserve funds,
-- collect participant money, initiate a payout, or enable a live payment path.

-- Composite keys allow child rows to prove that all linked records belong to
-- the same bill/participant, rather than merely referencing unrelated UUIDs.
ALTER TABLE public.split_bill_settlements
  ADD CONSTRAINT split_bill_settlements_id_bill_unique UNIQUE (id, bill_id);

ALTER TABLE public.split_bill_participant_payments
  ADD CONSTRAINT split_bill_payments_id_bill_participant_user_unique
  UNIQUE (id, bill_id, participant_id, user_id);

-- One hold per participant payment. A hold points at the pending NGN wallet
-- debit that reserves the participant's share; it is not treated as collected
-- until a later server-side transaction confirms the collection.
CREATE TABLE public.split_bill_settlement_holds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL,
  bill_id uuid NOT NULL,
  participant_id uuid NOT NULL,
  payment_id uuid NOT NULL UNIQUE,
  user_id uuid NOT NULL,
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE RESTRICT,
  wallet_ledger_id uuid NOT NULL UNIQUE REFERENCES public.account_ledger(id) ON DELETE RESTRICT,
  amount numeric(20,2) NOT NULL CHECK (amount > 0 AND amount = round(amount,2)),
  currency text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
  status text NOT NULL DEFAULT 'reserved'
    CHECK (status IN ('reserved','collected','released','refunded')),
  reserved_at timestamptz NOT NULL DEFAULT now(),
  collected_at timestamptz,
  released_at timestamptz,
  refunded_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT split_bill_hold_settlement_bill_fk
    FOREIGN KEY (settlement_id,bill_id)
    REFERENCES public.split_bill_settlements(id,bill_id) ON DELETE RESTRICT,
  CONSTRAINT split_bill_hold_payment_scope_fk
    FOREIGN KEY (payment_id,bill_id,participant_id,user_id)
    REFERENCES public.split_bill_participant_payments(id,bill_id,participant_id,user_id) ON DELETE RESTRICT,
  CONSTRAINT split_bill_hold_status_timestamps CHECK (
    (status = 'reserved' AND collected_at IS NULL AND released_at IS NULL AND refunded_at IS NULL)
    OR (status = 'collected' AND collected_at IS NOT NULL AND released_at IS NULL AND refunded_at IS NULL)
    OR (status = 'released' AND collected_at IS NULL AND released_at IS NOT NULL AND refunded_at IS NULL)
    OR (status = 'refunded' AND collected_at IS NOT NULL AND refunded_at IS NOT NULL AND released_at IS NULL)
  )
);
ALTER TABLE public.split_bill_settlement_holds ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.split_bill_settlement_holds TO authenticated;
GRANT ALL ON public.split_bill_settlement_holds TO service_role;
CREATE POLICY split_bill_settlement_holds_read
  ON public.split_bill_settlement_holds FOR SELECT TO authenticated
  USING (
    user_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.split_bills b
      WHERE b.id = bill_id AND b.creator_id = auth.uid()
    )
  );
CREATE INDEX split_bill_holds_settlement_status_idx
  ON public.split_bill_settlement_holds(settlement_id,status);
CREATE INDEX split_bill_holds_user_created_idx
  ON public.split_bill_settlement_holds(user_id,created_at DESC);

-- Required by the journal's composite foreign key: prove the hold,
-- settlement and bill are the same linked record.
ALTER TABLE public.split_bill_settlement_holds
  ADD CONSTRAINT split_bill_holds_id_settlement_bill_unique
  UNIQUE (id,settlement_id,bill_id);

-- Prevent a hold from pointing at somebody else's wallet or an unrelated
-- ledger row. The linked wallet entry must be the NGN withdrawal reservation
-- for exactly this participant and amount.
CREATE FUNCTION public.validate_split_bill_settlement_hold()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.accounts a
    JOIN public.account_ledger l
      ON l.account_id=a.id
     AND l.user_id=a.user_id
     AND l.currency=a.currency
    JOIN public.split_bill_participant_payments p
      ON p.id=NEW.payment_id
     AND p.bill_id=NEW.bill_id
     AND p.participant_id=NEW.participant_id
     AND p.user_id=NEW.user_id
    WHERE a.id=NEW.account_id
      AND a.user_id=NEW.user_id
      AND a.currency='NGN'
      AND l.id=NEW.wallet_ledger_id
      AND l.kind='withdrawal'
      AND l.amount=NEW.amount
      AND l.currency='NGN'
      AND p.amount=NEW.amount
  ) THEN
    RAISE EXCEPTION 'Settlement hold must match the participant NGN wallet reservation';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.validate_split_bill_settlement_hold() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER split_bill_settlement_hold_validate
  BEFORE INSERT OR UPDATE ON public.split_bill_settlement_holds
  FOR EACH ROW EXECUTE FUNCTION public.validate_split_bill_settlement_hold();

-- Append-only subledger for the segregated amount owed to participants/vendor.
-- Credits increase the amount held for this bill; debits reduce it. This is
-- accounting evidence, not a bank account or proof of external cash custody.
CREATE TABLE public.split_bill_settlement_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL,
  bill_id uuid NOT NULL,
  hold_id uuid REFERENCES public.split_bill_settlement_holds(id) ON DELETE RESTRICT,
  entry_type text NOT NULL CHECK (entry_type IN (
    'participant_collection','vendor_payout','payout_reversal','participant_refund'
  )),
  direction text NOT NULL CHECK (direction IN ('credit','debit')),
  amount numeric(20,2) NOT NULL CHECK (amount > 0 AND amount = round(amount,2)),
  currency text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
  idempotency_key text NOT NULL UNIQUE,
  provider_reference text UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT split_bill_ledger_settlement_bill_fk
    FOREIGN KEY (settlement_id,bill_id)
    REFERENCES public.split_bill_settlements(id,bill_id) ON DELETE RESTRICT,
  CONSTRAINT split_bill_ledger_hold_scope_fk
    FOREIGN KEY (hold_id,settlement_id,bill_id)
    REFERENCES public.split_bill_settlement_holds(id,settlement_id,bill_id) ON DELETE RESTRICT,
  CONSTRAINT split_bill_ledger_entry_direction CHECK (
    (entry_type IN ('participant_collection','payout_reversal') AND direction='credit')
    OR (entry_type IN ('vendor_payout','participant_refund') AND direction='debit')
  ),
  CONSTRAINT split_bill_ledger_hold_requirement CHECK (
    (entry_type IN ('participant_collection','participant_refund') AND hold_id IS NOT NULL)
    OR (entry_type IN ('vendor_payout','payout_reversal') AND hold_id IS NULL)
  )
);
ALTER TABLE public.split_bill_settlement_ledger ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.split_bill_settlement_ledger TO authenticated;
GRANT ALL ON public.split_bill_settlement_ledger TO service_role;
CREATE POLICY split_bill_settlement_ledger_read
  ON public.split_bill_settlement_ledger FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.split_bills b
      WHERE b.id = bill_id
        AND (b.creator_id = auth.uid() OR public.is_split_participant(b.id,auth.uid()))
    )
  );
CREATE INDEX split_bill_settlement_ledger_bill_time_idx
  ON public.split_bill_settlement_ledger(bill_id,created_at);
CREATE INDEX split_bill_settlement_ledger_settlement_time_idx
  ON public.split_bill_settlement_ledger(settlement_id,created_at);
CREATE UNIQUE INDEX split_bill_one_vendor_payout_entry
  ON public.split_bill_settlement_ledger(settlement_id)
  WHERE entry_type='vendor_payout';
CREATE UNIQUE INDEX split_bill_one_collection_entry_per_hold
  ON public.split_bill_settlement_ledger(hold_id)
  WHERE entry_type='participant_collection';
CREATE UNIQUE INDEX split_bill_one_refund_entry_per_hold
  ON public.split_bill_settlement_ledger(hold_id)
  WHERE entry_type='participant_refund';

-- The journal is immutable. Corrections must be represented by compensating
-- entries, never UPDATE or DELETE.
CREATE TRIGGER split_bill_settlement_ledger_immutable
  BEFORE UPDATE OR DELETE ON public.split_bill_settlement_ledger
  FOR EACH ROW EXECUTE FUNCTION public.reject_financial_history_mutation();

COMMENT ON TABLE public.split_bill_settlement_holds IS
  'Per-participant NGN wallet reservations; reserved funds are not counted as collected.';
COMMENT ON TABLE public.split_bill_settlement_ledger IS
  'Append-only NGN vendor Split Bill subledger; entries record collection, payout and compensating movements.';
