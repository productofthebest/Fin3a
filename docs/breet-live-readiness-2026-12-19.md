# Fin3a Breet live-readiness verification — 19 December 2026

## Scope and safety
This is a read-only inspection of the connected Fin3a Supabase database and repository state. No provider request, customer financial write, migration, or money movement was performed.

The owner reports that live Breet API credentials have been connected. This inspection did not read, print, or test secret values; credential presence and provider authentication therefore remain unverified.

## Observed production database state
- Supabase is enabled for Lovable project `76764e15-475e-4d66-946e-370919b4ed69`.
- Latest applied Drizzle migration is `0051_breet_stablecoin_withdrawals.sql` (migration journal row id 52; created_at 1796814051018).
- Branch migrations `0052` through `0058` are not recorded as applied in the connected database.
- `breet_stablecoin_withdrawals`: 0 rows.
- `breet_provider_events`: 0 rows.
- `account_ledger` rows with provider `breet_withdrawal`: 0 rows.
- `public.breet_payouts_live_enabled()` currently returns false.
- The Breet withdrawal tables have RLS enabled (not FORCE RLS).
- The three legacy Breet RPCs `reserve_breet_withdrawal`, `mark_breet_withdrawal_submission`, and `apply_breet_withdrawal_evidence` are still executable by service_role in the connected database. Migration `0057_breet_withdrawal_rpc_lockdown.sql`, which revokes those grants, is not applied there. The database kill switch currently returns false, and there are no Breet withdrawal rows.
- The Lovable project is published, but its latest linked commit is still `7184c09bc0dbcd565ae2327f7a4ad7d658e3bdb6` (main). The Breet feature branch is not the deployed Lovable project commit.

## Code change prepared on the feature branch
- Breet's current API documentation permits authenticated GET requests using the selected `sandbox` or `production` environment.
- The existing provider adapter incorrectly required sandbox mode and a withdrawal PIN for every request, which prevented read-only production status reconciliation.
- Updated the adapter to separate read-only API configuration from sandbox-only submission configuration:
  - read-only withdrawal lookup can use production credentials and does not require the withdrawal PIN or submit feature flag;
  - withdrawal POST remains sandbox-only, requires the explicit sandbox flag and PIN, and rejects production before making any network request;
  - no production submission path was enabled.\n- Added authenticated read-only pricing retrieval: `GET /payments/supported-assets-info` supplies enabled stablecoin networks/current network fees, and `GET /users/fetch-integration` supplies the current `withdrawalFeeBearer`. The server returns only the supported stablecoin fee data and bearer setting, not account balances, personal data, webhook secrets or API credentials.
- Updated the authenticated status server function to use the read-only provider configuration check.
- Added tests for production GET lookup, production POST rejection before network access, and missing/invalid read-only configuration.
- This code is committed to `codex/breet-stablecoin-withdrawals`; it is not deployed to the published Lovable app.

## Current Breet contract details relevant to reconciliation
- Stablecoin withdrawal submission: `POST /payments/withdraw/address`; accepted response returns a provider withdrawal id. HTTP 200 means initiated, not completed.
- Withdrawal lookup: `GET /payments/withdrawal/{id}`, where the path accepts provider ID or externalId.
- Withdrawal webhooks include pending, processing, rejected, completed, and reversed lifecycle events.
- Breet also provides outgoing webhook event listing and individual event retrieval; stored webhook events are retained for seven days.
- The published withdrawal lookup example includes `amount`, `originalAmount`, `currency`, `status`, `reference`, `externalId`, `fee`, and destination token/network/address metadata. It does not show `payoutAmount`, `meta.feeBearer`, or a transaction hash in the example.
- The current Fin3a reconciler deliberately refuses finalization when required fee-bearer/payout evidence is absent. Do not weaken this check by assuming the configured fee bearer or deriving recipient settlement without provider evidence.

## Latest fee-pricing correction\n- Current Breet withdrawal-fee configuration is not safe to hardcode: the official `GET /payments/supported-assets-info` endpoint returns the currently enabled token/network combinations and their fees, while account details expose `withdrawalFeeBearer`. The public docs' example fees differ from the older Fin3a contact notes, so production quotes must use the authenticated integration's current values and snapshot them per withdrawal.
- Updated `calculateCustomerPaysQuote` so stablecoin withdrawals require both an exact current provider network-fee quote and the verified Breet `withdrawalFeeBearer` setting. For `user`, the provider network fee is deducted from the recipient payout and is not added again to the customer debit; for `business`, the provider fee is passed through as an added customer debit. No static Breet network-fee constants remain in this quote calculation.
- Added regressions for both fee-bearer modes and for missing live fee/bearer evidence. This is calculation/test work only; no production withdrawal route was activated.
\n## Required before production withdrawal activation
1. Apply and verify migrations 0052–0058 in order through the managed Drizzle migration workflow, after reviewing their SQL against the live schema. Do not run ad-hoc DDL through the SQL console.
2. Verify the 0057 RPC lockdown is applied and confirm the legacy RPC execute grants are revoked.
3. Implement and test a replacement reservation/finalization RPC set that atomically:
   - locks the customer's USD account and a global Breet USD treasury row;
   - checks spendable customer balance and global available provider balance;
   - records a customer debit/reservation and a treasury reservation in the same transaction;
   - uses an idempotency key and immutable fee/fee-bearer snapshots;
   - handles definitive rejection/reversal release and completed payout exactly once;
   - puts unknown or contradictory outcomes into review without releasing funds.
4. Reconcile pooled Breet USD balance against aggregate Fin3a USD customer liabilities, pending withdrawals, reservations and a safety buffer. A provider balance snapshot alone is not a reservation.
5. Obtain Breet-confirmed webhook payload samples that contain the authoritative fee-bearer, fee, payout amount and transaction-hash evidence, or obtain a written contract explaining how these values can be verified. The current public lookup example does not supply all fields Fin3a currently requires.
6. Implement the withdrawal webhook endpoint with secret and trusted-source validation, append-only raw event evidence, eventId deduplication, eventTime ordering, independent GET lookup, and atomic status transitions.
7. Test production configuration with read-only GET endpoints only, then test all submission/reversal cases in sandbox. Do not submit a real withdrawal as a connectivity test.
8. Obtain an explicit operational go-live approval after database, treasury, compliance, provider and reconciliation sign-off.

## Activation state
- Production withdrawal submission remains disabled in code.
- Database payout kill switch remains false.
- No customer money has been moved.
- PR #111 remains draft.
