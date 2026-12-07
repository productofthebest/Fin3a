-- Separate NGN vendor payout-attempt lifecycle. No provider integration or money movement.
-- Attempts reference immutable preparations and retain only non-sensitive provider evidence.

CREATE TABLE public.split_bill_vendor_payout_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  preparation_id uuid NOT NULL
    REFERENCES public.split_bill_vendor_payout_preparations(id) ON DELETE RESTRICT,
  provider_reference text NOT NULL UNIQUE
    CHECK (provider_reference ~ '^F3SV-[A-Za-z0-9-]{16,100}$'),
  idempotency_key text NOT NULL UNIQUE
    CHECK (length(btrim(idempotency_key)) BETWEEN 16 AND 200),
  status text NOT NULL DEFAULT 'queued'
    CHECK (status IN ('queued','submitting','pending','successful','failed','unknown')),
  provider_transfer_id text UNIQUE
    CHECK (provider_transfer_id IS NULL OR length(provider_transfer_id) BETWEEN 1 AND 160),
  error_code text
    CHECK (error_code IS NULL OR error_code ~ '^[A-Z0-9_]{1,64}$'),
  queued_at timestamptz NOT NULL DEFAULT now(),
  submitting_at timestamptz,
  pending_at timestamptz,
  successful_at timestamptz,
  failed_at timestamptz,
  unknown_at timestamptz,
  last_reconciled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX split_bill_vendor_payout_attempts_preparation_created_idx
  ON public.split_bill_vendor_payout_attempts(preparation_id,created_at DESC);
CREATE UNIQUE INDEX split_bill_vendor_payout_attempts_one_active_idx
  ON public.split_bill_vendor_payout_attempts(preparation_id)
  WHERE status IN ('queued','submitting','pending','unknown');

ALTER TABLE public.split_bill_vendor_payout_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.split_bill_vendor_payout_attempts FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.split_bill_vendor_payout_attempts TO service_role;

CREATE OR REPLACE FUNCTION public.create_ngn_vendor_payout_attempt(
  _preparation_id uuid,
  _provider_reference text,
  _idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public
AS $$
DECLARE
  _preparation public.split_bill_vendor_payout_preparations;
  _existing public.split_bill_vendor_payout_attempts;
  _attempt public.split_bill_vendor_payout_attempts;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Service role required'; END IF;
  IF _preparation_id IS NULL OR _provider_reference IS NULL
     OR _provider_reference !~ '^F3SV-[A-Za-z0-9-]{16,100}$'
     OR _idempotency_key IS NULL OR length(btrim(_idempotency_key)) NOT BETWEEN 16 AND 200 THEN
    RAISE EXCEPTION 'Invalid payout attempt request';
  END IF;

  SELECT * INTO _preparation
  FROM public.split_bill_vendor_payout_preparations
  WHERE id=_preparation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Payout preparation not found'; END IF;

  -- Resolve an idempotency key first so a key reused across preparations
  -- can never return another bill's attempt identity.
  SELECT * INTO _existing
  FROM public.split_bill_vendor_payout_attempts
  WHERE idempotency_key=_idempotency_key;
  IF FOUND THEN
    IF _existing.preparation_id<>_preparation_id THEN
      RAISE EXCEPTION 'Payout attempt idempotency key conflict';
    END IF;
    RETURN jsonb_build_object('status','existing','attempt_id',_existing.id,
      'attempt_status',_existing.status,'provider_reference',_existing.provider_reference);
  END IF;

  SELECT * INTO _existing
  FROM public.split_bill_vendor_payout_attempts
  WHERE preparation_id=_preparation_id
  ORDER BY created_at DESC,id DESC LIMIT 1;
  IF FOUND AND _existing.status<>'failed' THEN
    RETURN jsonb_build_object('status','attempt_exists','attempt_id',_existing.id,
      'attempt_status',_existing.status,'provider_reference',_existing.provider_reference);
  END IF;
    RAISE EXCEPTION 'Previous payout attempt is unresolved';
  END IF;
  IF _provider_reference=_preparation.payout_reference
     AND EXISTS (SELECT 1 FROM public.split_bill_vendor_payout_attempts
                 WHERE provider_reference=_provider_reference) THEN
    RAISE EXCEPTION 'Provider reference already used';
  END IF;

  INSERT INTO public.split_bill_vendor_payout_attempts(
    preparation_id,provider_reference,idempotency_key
  ) VALUES (_preparation_id,_provider_reference,_idempotency_key)
  RETURNING * INTO _attempt;

  RETURN jsonb_build_object('status','created','attempt_id',_attempt.id,
    'attempt_status',_attempt.status,'provider_reference',_attempt.provider_reference);
END;
$$;

CREATE OR REPLACE FUNCTION public.transition_ngn_vendor_payout_attempt(
  _attempt_id uuid,
  _next_status text,
  _provider_reference text DEFAULT NULL,
  _currency text DEFAULT NULL,
  _amount numeric DEFAULT NULL,
  _provider_transfer_id text DEFAULT NULL,
  _error_code text DEFAULT NULL,
  _reconciliation boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public
AS $$
DECLARE
  _attempt public.split_bill_vendor_payout_attempts;
  _preparation public.split_bill_vendor_payout_preparations;
  _allowed boolean := false;
  _now timestamptz := now();
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Service role required'; END IF;
  IF _next_status NOT IN ('queued','submitting','pending','successful','failed','unknown') THEN
    RAISE EXCEPTION 'Invalid payout attempt state';
  END IF;

  SELECT * INTO _attempt FROM public.split_bill_vendor_payout_attempts
  WHERE id=_attempt_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Payout attempt not found'; END IF;
  SELECT * INTO _preparation FROM public.split_bill_vendor_payout_preparations
  WHERE id=_attempt.preparation_id;

  _allowed := CASE _attempt.status
    WHEN 'queued' THEN _next_status IN ('submitting','failed')
    WHEN 'submitting' THEN _next_status IN ('pending','successful','failed','unknown')
    WHEN 'pending' THEN _next_status IN ('successful','failed','unknown') OR (_reconciliation AND _next_status='pending')
    WHEN 'unknown' THEN _reconciliation AND _next_status IN ('pending','successful','failed','unknown')
    ELSE false
  END;
  IF NOT _allowed THEN RAISE EXCEPTION 'Invalid payout attempt state transition'; END IF;
  IF _attempt.status='unknown' AND NOT _reconciliation THEN
    RAISE EXCEPTION 'Unknown outcomes require reconciliation';
  END IF;
  IF _next_status='successful' AND (
       _provider_reference IS DISTINCT FROM _attempt.provider_reference
       OR _currency IS DISTINCT FROM 'NGN'
       OR _amount IS DISTINCT FROM _preparation.amount
       OR _provider_transfer_id IS NULL OR btrim(_provider_transfer_id)=''
  ) THEN
    RAISE EXCEPTION 'Successful provider evidence does not match prepared payout';
  END IF;
  IF _error_code IS NOT NULL AND _error_code !~ '^[A-Z0-9_]{1,64}$' THEN
    RAISE EXCEPTION 'Invalid non-sensitive provider error code';
  END IF;

  UPDATE public.split_bill_vendor_payout_attempts SET
    status=_next_status,
    provider_transfer_id=COALESCE(_provider_transfer_id,provider_transfer_id),
    error_code=CASE WHEN _next_status IN ('failed','unknown') THEN _error_code ELSE NULL END,
    submitting_at=CASE WHEN _next_status='submitting' THEN _now ELSE submitting_at END,
    pending_at=CASE WHEN _next_status='pending' AND pending_at IS NULL THEN _now ELSE pending_at END,
    successful_at=CASE WHEN _next_status='successful' THEN _now ELSE successful_at END,
    failed_at=CASE WHEN _next_status='failed' THEN _now ELSE failed_at END,
    unknown_at=CASE WHEN _next_status='unknown' THEN _now ELSE unknown_at END,
    last_reconciled_at=CASE WHEN _reconciliation THEN _now ELSE last_reconciled_at END,
    updated_at=_now
  WHERE id=_attempt_id;

  RETURN jsonb_build_object('attempt_id',_attempt_id,'status',_next_status,
    'provider_reference',_attempt.provider_reference);
END;
$$;

REVOKE ALL ON FUNCTION public.create_ngn_vendor_payout_attempt(uuid,text,text)
  FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.transition_ngn_vendor_payout_attempt(uuid,text,text,text,numeric,text,text,boolean)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.create_ngn_vendor_payout_attempt(uuid,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.transition_ngn_vendor_payout_attempt(uuid,text,text,text,numeric,text,text,boolean)
  TO service_role;

COMMENT ON TABLE public.split_bill_vendor_payout_attempts IS
  'Server-only payout attempt lifecycle. Contains references, states and safe codes only; never stores account numbers or raw provider responses. Does not complete or pay a settlement.';
