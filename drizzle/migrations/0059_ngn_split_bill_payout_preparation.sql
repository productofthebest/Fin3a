-- Prepare (but never submit) an all-or-nothing NGN vendor payout.
-- This migration creates an immutable preparation record only. It does not
-- call Flutterwave, move funds, debit wallets, or mark a settlement complete.

ALTER TABLE public.split_bill_vendor_beneficiaries
  ADD CONSTRAINT split_bill_vendor_beneficiary_id_bill_unique UNIQUE (id,bill_id);

CREATE TABLE public.split_bill_vendor_payout_preparations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL UNIQUE
    REFERENCES public.split_bill_settlements(id) ON DELETE RESTRICT,
  bill_id uuid NOT NULL UNIQUE REFERENCES public.split_bills(id) ON DELETE RESTRICT,
  beneficiary_id uuid NOT NULL
    REFERENCES public.split_bill_vendor_beneficiaries(id) ON DELETE RESTRICT,
  payout_reference text NOT NULL UNIQUE,
  idempotency_key text NOT NULL UNIQUE,
  amount numeric(20,2) NOT NULL CHECK (amount > 0 AND amount = round(amount,2)),
  currency text NOT NULL DEFAULT 'NGN' CHECK (currency='NGN'),
  bank_code text NOT NULL,
  bank_name text NOT NULL,
  account_name text NOT NULL,
  account_number_last4 text NOT NULL CHECK (account_number_last4 ~ '^[0-9]{4}$'),
  status text NOT NULL DEFAULT 'prepared' CHECK (status='prepared'),
  prepared_by uuid NOT NULL,
  prepared_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT split_bill_payout_preparation_settlement_bill_fk
    FOREIGN KEY (settlement_id,bill_id)
    REFERENCES public.split_bill_settlements(id,bill_id) ON DELETE RESTRICT,
  CONSTRAINT split_bill_payout_preparation_beneficiary_bill_fk
    FOREIGN KEY (beneficiary_id,bill_id)
    REFERENCES public.split_bill_vendor_beneficiaries(id,bill_id) ON DELETE RESTRICT
);

ALTER TABLE public.split_bill_vendor_payout_preparations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.split_bill_vendor_payout_preparations FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.split_bill_vendor_payout_preparations TO authenticated;
GRANT ALL ON public.split_bill_vendor_payout_preparations TO service_role;

CREATE POLICY split_bill_vendor_payout_preparation_read
  ON public.split_bill_vendor_payout_preparations FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.split_bills b
      WHERE b.id=bill_id
        AND (b.creator_id=auth.uid() OR public.is_split_participant(b.id,auth.uid()))
    )
  );

CREATE OR REPLACE FUNCTION public.prepare_ngn_vendor_split_payout(
  _bill_id uuid,
  _payout_reference text,
  _idempotency_key text,
  _prepared_by uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _bill public.split_bills;
  _settlement public.split_bill_settlements;
  _beneficiary public.split_bill_vendor_beneficiaries;
  _existing public.split_bill_vendor_payout_preparations;
  _payment_count integer;
  _participant_count integer;
  _collected_payment_count integer;
  _collected_hold_count integer;
  _collection_journal_count integer;
  _journal_total numeric(20,2);
  _hold_total numeric(20,2);
BEGIN
  IF auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'Service role required';
  END IF;
  IF _bill_id IS NULL OR _prepared_by IS NULL
     OR _payout_reference IS NULL OR _payout_reference !~ '^F3SV-[A-Za-z0-9-]{16,100}$'
     OR _idempotency_key IS NULL OR length(btrim(_idempotency_key)) < 16
     OR length(_idempotency_key) > 200 THEN
    RAISE EXCEPTION 'Invalid payout preparation request';
  END IF;

  -- Serialize all preparation attempts for this bill.
  SELECT * INTO _bill FROM public.split_bills
  WHERE id=_bill_id FOR UPDATE;
  IF NOT FOUND OR _bill.settlement_mode <> 'ngn_vendor'
     OR _bill.currency <> 'NGN' OR _bill.settlement_status <> 'funded'
     OR _bill.status <> 'open' THEN
    RAISE EXCEPTION 'NGN vendor bill is not fully funded and eligible';
  END IF;
  IF _bill.creator_id <> _prepared_by THEN
    RAISE EXCEPTION 'Only the bill creator may prepare this payout';
  END IF;

  SELECT * INTO _settlement FROM public.split_bill_settlements
  WHERE bill_id=_bill.id FOR UPDATE;
  IF NOT FOUND OR _settlement.status <> 'funded'
     OR _settlement.currency <> 'NGN'
     OR _settlement.expected_amount <> _bill.total_amount
     OR _settlement.collected_amount <> _settlement.expected_amount
     OR _settlement.funded_at IS NULL THEN
    RAISE EXCEPTION 'Settlement is not fully funded';
  END IF;

  SELECT * INTO _existing
  FROM public.split_bill_vendor_payout_preparations
  WHERE settlement_id=_settlement.id;
  IF FOUND THEN
    IF _existing.idempotency_key <> _idempotency_key THEN
      RETURN jsonb_build_object(
        'status','already_prepared','preparation_id',_existing.id,
        'payout_reference',_existing.payout_reference,'duplicate',true
      );
    END IF;
    RETURN jsonb_build_object(
      'status','prepared','preparation_id',_existing.id,
      'payout_reference',_existing.payout_reference,'duplicate',true
    );
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.split_bill_vendor_payout_preparations
    WHERE idempotency_key=_idempotency_key
  ) THEN
    RAISE EXCEPTION 'Payout preparation idempotency key conflict';
  END IF;

  SELECT count(*) INTO _participant_count
  FROM public.split_bill_participants
  WHERE bill_id=_bill.id;
  SELECT count(DISTINCT p.participant_id),
         count(DISTINCT p.participant_id) FILTER (WHERE p.status='collected')
  INTO _payment_count,_collected_payment_count
  FROM public.split_bill_participant_payments p
  WHERE p.bill_id=_bill.id;
  SELECT count(DISTINCT h.participant_id),COALESCE(sum(h.amount),0)
  INTO _collected_hold_count,_hold_total
  FROM public.split_bill_settlement_holds h
  WHERE h.settlement_id=_settlement.id AND h.status='collected';
  SELECT count(DISTINCT l.hold_id),COALESCE(sum(l.amount),0)
  INTO _collection_journal_count,_journal_total
  FROM public.split_bill_settlement_ledger l
  WHERE l.settlement_id=_settlement.id
    AND l.entry_type='participant_collection'
    AND l.direction='credit' AND l.currency='NGN';

  IF _participant_count=0 OR _payment_count<>_participant_count
     OR _collected_payment_count<>_participant_count
     OR _collected_hold_count<>_participant_count
     OR _collection_journal_count<>_participant_count
     OR _hold_total<>_bill.total_amount
     OR _journal_total<>_bill.total_amount THEN
    RAISE EXCEPTION 'Every participant payment, hold and collection journal entry must be collected';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.split_bill_participants p
    WHERE p.bill_id=_bill.id
      AND (p.acceptance_status<>'accepted' OR p.payment_authorized_at IS NULL)
  ) THEN
    RAISE EXCEPTION 'Every participant must have accepted and authorised payment';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.split_bill_participant_payments p
    JOIN public.split_bill_settlement_holds h ON h.payment_id=p.id
    JOIN public.account_ledger a ON a.id=p.ledger_id
    WHERE p.bill_id=_bill.id
      AND p.id=(SELECT latest.id FROM public.split_bill_participant_payments latest
               WHERE latest.participant_id=p.participant_id
               ORDER BY latest.created_at DESC,latest.id DESC LIMIT 1)
      AND (p.status<>'collected' OR h.status<>'collected'
        OR a.status<>'completed' OR a.kind<>'withdrawal'
        OR a.currency<>'NGN' OR a.amount<>p.amount
        OR h.amount<>p.amount OR h.currency<>'NGN')
  ) THEN
    RAISE EXCEPTION 'Participant collection evidence is inconsistent';
  END IF;

  SELECT b.* INTO _beneficiary
  FROM public.split_bill_vendor_beneficiaries b
  JOIN public.split_bill_vendor_bank_secrets s ON s.beneficiary_id=b.id
  WHERE b.id=_settlement.vendor_beneficiary_id
    AND b.bill_id=_bill.id AND b.created_by=_bill.creator_id
    AND b.country_code='NG' AND b.currency='NGN'
    AND b.verification_status='verified' AND b.verified_at IS NOT NULL
    AND octet_length(s.account_number_ciphertext)=38
    AND s.encryption_key_version ~ '^v[1-9][0-9]{0,3}$'
  FOR SHARE OF b,s;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Immutable verified vendor beneficiary and encrypted account are required';
  END IF;

  INSERT INTO public.split_bill_vendor_payout_preparations(
    settlement_id,bill_id,beneficiary_id,payout_reference,idempotency_key,
    amount,currency,bank_code,bank_name,account_name,account_number_last4,
    prepared_by
  ) VALUES (
    _settlement.id,_bill.id,_beneficiary.id,_payout_reference,_idempotency_key,
    _settlement.expected_amount,'NGN',_beneficiary.bank_code,_beneficiary.bank_name,
    _beneficiary.account_name,_beneficiary.account_number_last4,_prepared_by
  ) RETURNING * INTO _existing;

  RETURN jsonb_build_object(
    'status','prepared','preparation_id',_existing.id,
    'payout_reference',_existing.payout_reference,
    'amount',_existing.amount,'currency',_existing.currency,
    'beneficiary_id',_existing.beneficiary_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.prepare_ngn_vendor_split_payout(uuid,text,text,uuid)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.prepare_ngn_vendor_split_payout(uuid,text,text,uuid)
  TO service_role;

COMMENT ON TABLE public.split_bill_vendor_payout_preparations IS
  'Immutable server-created NGN vendor payout preparation records. Prepared does not mean submitted, paid, or externally settled.';
