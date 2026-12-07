#!/usr/bin/env bash
set -euo pipefail

# The preceding SQL contract commits one funded settlement and one successful
# evidence-validated payout attempt. Race twelve independent PostgreSQL clients.
mkdir -p /tmp/ngn-vendor-finalization-race
for i in $(seq 1 12); do
  (
    if psql -X -v ON_ERROR_STOP=1 -Atqc "
      BEGIN;
      SELECT set_config('request.jwt.claim.role','service_role',true);
      SELECT public.finalize_ngn_vendor_split_settlement(
        '59000000-0000-4000-8000-000000000005',
        (SELECT a.id
         FROM public.split_bill_vendor_payout_attempts a
         JOIN public.split_bill_vendor_payout_preparations p ON p.id=a.preparation_id
         WHERE p.settlement_id='59000000-0000-4000-8000-000000000005'
           AND a.status='successful'
         LIMIT 1)
      );
      COMMIT;
    " > "/tmp/ngn-vendor-finalization-race/$i.out" 2>&1; then
      echo success > "/tmp/ngn-vendor-finalization-race/$i.status"
    else
      echo rejected > "/tmp/ngn-vendor-finalization-race/$i.status"
    fi
  ) &
done
wait

successes=$(grep -l '^success$' /tmp/ngn-vendor-finalization-race/*.status | wc -l)
rejected=$(grep -l '^rejected$' /tmp/ngn-vendor-finalization-race/*.status | wc -l)
if [[ "$successes" -ne 1 || "$rejected" -ne 11 ]]; then
  cat /tmp/ngn-vendor-finalization-race/*.out
  echo "Expected one successful finalization and eleven rejected duplicates; got $successes success / $rejected rejected"
  exit 1
fi

for result in /tmp/ngn-vendor-finalization-race/*.out; do
  if grep -q 'ERROR:' "$result" && ! grep -q 'Only a funded, uncompleted settlement can be finalized' "$result"; then
    cat "$result"
    echo "Unexpected database error during finalization race"
    exit 1
  fi
done

final_state=$(psql -X -Atqc "
  SELECT s.status || '|' || b.settlement_status || '|' ||
         (s.completed_at IS NOT NULL)::text || '|' ||
         (s.provider_transfer_id = a.provider_transfer_id)::text
  FROM public.split_bill_settlements s
  JOIN public.split_bills b ON b.id=s.bill_id
  JOIN public.split_bill_vendor_payout_preparations p ON p.settlement_id=s.id
  JOIN public.split_bill_vendor_payout_attempts a ON a.preparation_id=p.id
  WHERE s.id='59000000-0000-4000-8000-000000000005'
    AND a.status='successful';
")
if [[ "$final_state" != "completed|completed|true|true" ]]; then
  echo "Concurrent settlement finalization invariant failed: $final_state"
  exit 1
fi
