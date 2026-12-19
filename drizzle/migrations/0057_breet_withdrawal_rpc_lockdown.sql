-- Keep the legacy Breet withdrawal RPCs inaccessible until the complete
-- fee-bearer, amount-evidence and event-ordering contract is implemented.
-- The app currently exposes read-only history/status only; no provider submit
-- or finalization path is enabled. A future reviewed migration may grant a
-- replacement, fully verified RPC set to service_role.
REVOKE ALL ON FUNCTION public.reserve_breet_withdrawal(uuid,uuid,bigint,text,text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.mark_breet_withdrawal_submission(text,text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.apply_breet_withdrawal_evidence(text,text,text,numeric,text,numeric,text,text,text,text,text,timestamptz,text)
  FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION public.reserve_breet_withdrawal(uuid,uuid,bigint,text,text,text,text) IS
  'LOCKED: withdrawal reservation is not callable until global Breet treasury reservation and fee-bearer terms are verified.';
COMMENT ON FUNCTION public.mark_breet_withdrawal_submission(text,text,text,text) IS
  'LOCKED: submission state transitions are not callable until a sandbox-only submit workflow is fully implemented.';
COMMENT ON FUNCTION public.apply_breet_withdrawal_evidence(text,text,text,numeric,text,numeric,text,text,text,text,text,timestamptz,text) IS
  'LOCKED: legacy finalization RPC does not persist/reconcile all Breet amount fields or fee-bearer evidence. Replace only with a reviewed full-evidence RPC.';
