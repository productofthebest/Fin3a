-- Disable the legacy direct currency-swap RPC at the database privilege boundary.
-- The frontend blocker is not a security boundary: callers could invoke this
-- SECURITY DEFINER function directly through PostgREST while EXECUTE is granted.
-- Keep the function and historical swap records intact; do not delete or rewrite
-- financial history. A future quote-bound implementation must use a new RPC.

REVOKE ALL PRIVILEGES
  ON FUNCTION public.execute_currency_swap(uuid, text, numeric, text, text)
  FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION public.execute_currency_swap(uuid, text, numeric, text, text) IS
  'DISABLED: legacy direct swap bypasses immutable customer-pays quote snapshots. EXECUTE revoked from API roles. Do not re-grant; replace only with a separately reviewed quote-bound RPC.';
