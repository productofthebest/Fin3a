#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL test database}"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

event_id="breet-concurrent-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}-${RANDOM}"
provider_id="breet-concurrent-trade-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}-${RANDOM}"
export READY_FILE="$tmp_dir/session-a-ready"

cat > "$tmp_dir/session-a.sql" <<'SQL'
BEGIN;
SELECT set_config('request.jwt.claim.role', 'service_role', true);
SELECT public.record_breet_webhook_event(
  :'event_id', 'trade.pending', now(), :'provider_id',
  '46.101.201.155'::inet, jsonb_build_object('event', 'trade.pending')
);
\! touch "$READY_FILE"
-- Keep the first transaction open so the second independent session must wait
-- on the event-ID advisory lock until the first event insert commits.
SELECT pg_sleep(8);
COMMIT;
SQL

cat > "$tmp_dir/session-b.sql" <<'SQL'
BEGIN;
SELECT set_config('request.jwt.claim.role', 'service_role', true);
SELECT public.record_breet_webhook_event(
  :'event_id', 'trade.pending', now(), :'provider_id',
  '46.101.201.155'::inet, jsonb_build_object('event', 'trade.pending')
);
COMMIT;
SQL

psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -v event_id="$event_id" -v provider_id="$provider_id" \
  -f "$tmp_dir/session-a.sql" >"$tmp_dir/session-a.out" 2>&1 &
session_a_pid=$!

for _ in $(seq 1 100); do
  [[ -f "$READY_FILE" ]] && break
  kill -0 "$session_a_pid" 2>/dev/null || {
    cat "$tmp_dir/session-a.out"
    echo "Session A exited before acquiring the event lock" >&2
    exit 1
  }
  sleep 0.1
done

if [[ ! -f "$READY_FILE" ]]; then
  cat "$tmp_dir/session-a.out"
  echo "Timed out waiting for session A to reach the in-transaction hold" >&2
  exit 1
fi

PGAPPNAME=breet-concurrency-session-b psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -v event_id="$event_id" -v provider_id="$provider_id" \
  -f "$tmp_dir/session-b.sql" >"$tmp_dir/session-b.out" 2>&1 &
session_b_pid=$!

# Confirm session B is actually blocked on the advisory lock while session A
# still owns it. This proves the test exercises concurrent duplicate delivery.
lock_observed=false
for _ in $(seq 1 50); do
  waiting="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
    -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'breet-concurrency-session-b' AND wait_event_type = 'Lock' AND wait_event = 'advisory';")"
  if [[ "$waiting" == "1" ]]; then
    lock_observed=true
    break
  fi
  kill -0 "$session_b_pid" 2>/dev/null || break
  sleep 0.1
done
if [[ "$lock_observed" != "true" ]]; then
  cat "$tmp_dir/session-a.out" "$tmp_dir/session-b.out" 2>/dev/null || true
  echo "Session B was not observed waiting on the event-ID advisory lock" >&2
  exit 1
fi

wait "$session_a_pid" || { cat "$tmp_dir/session-a.out"; exit 1; }
wait "$session_b_pid" || { cat "$tmp_dir/session-b.out"; exit 1; }

if ! grep -q '"status": "stored"' "$tmp_dir/session-a.out"; then
  cat "$tmp_dir/session-a.out"
  echo "First concurrent delivery was not stored" >&2
  exit 1
fi

if ! grep -q '"status": "duplicate"' "$tmp_dir/session-b.out"; then
  cat "$tmp_dir/session-b.out"
  echo "Second concurrent delivery did not return duplicate" >&2
  exit 1
fi

event_count="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "SELECT count(*) FROM public.breet_webhook_events WHERE event_id = '$event_id';")"
[[ "$event_count" == "1" ]] || {
  echo "Expected exactly one persisted webhook event, found: $event_count" >&2
  exit 1
}

echo "Concurrent duplicate-delivery regression passed: session A stored; session B returned duplicate; one event row persisted."
