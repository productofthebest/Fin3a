# Breet-backed conversions and stablecoin withdrawals — implementation plan

Scope: plan only. Nothing is built, migrated, configured or called until this plan is approved. Everything below stays sandbox-only and switched off.

## Headline findings (verified this turn against docs.breet.io OpenAPI and project code)

1. **The two conversion endpoints cannot be verified today.** Both `POST /payments/fiat-to-usd` and `POST /payments/convert` document a 200 response of `{message, success:true, data:{}}`. They return no conversion ID, rate, source amount or destination amount. They take no client reference, and no GET lookup or webhook event for conversions is documented. Under the "no credit on acceptance" rule, Fin3a cannot post a conversion to the ledger from these calls alone. Conversions therefore ship as a **fail-closed, blocked state** until Breet confirms a verification contract (blocker B1).
2. **Stablecoin withdrawal can be verified.** `POST /payments/withdraw/address` accepts `externalId` and returns `data.id`. `GET /payments/withdrawal/{id}` accepts either the id or the externalId, and returns status, amount, fee, txHash and meta. The `withdrawal.*` webhooks are documented and authenticated with `x-webhook-secret`. This path can be built end to end in sandbox.
3. **Breet balances belong to the business, not to each customer.** Breet holds Fin3a's single business balance. The phrase "converts the customer's NGN balance" really means converting Fin3a's pooled NGN at Breet. Customer NGN is collected through Flutterwave, not Breet. Before conversions can go live, Fin3a needs a treasury rule for how NGN reaches the Breet balance (blocker B2).
4. **Withdrawals need a PIN and a fixed IP.** They require the dashboard transaction PIN, which would be a new secret `BREET_TRANSACTION_PIN`. They are also subject to Breet's IP allow-list, so production needs the existing fixed-egress relay (`payout-relay/`) and its whitelisting gate, the same as NGN bank withdrawals.

## A. Current inventory (read this turn)

- `src/lib/breet-crypto.functions.ts` (266 lines). This holds the Breet config (`BREET_APP_ID`, `BREET_APP_SECRET`, and `BREET_ENV` with a non-"production" value treated as sandbox), a private `fetch` helper to `https://api.breet.io/v1`, and asset sync, enable, address reconcile and generate. **Preserved unchanged** except for extracting the HTTP helper (see below).
- `src/lib/accounts.functions.ts` → `executeSwap`. This calls the DB `execute_currency_swap` at the Admin-set `fx_settings` rate and is rate-limited through `consume_rate_limit('swap')`.
- `src/lib/transaction-fees.ts`, plus the tables `fee_versions`, `payment_fee_snapshots` and `revenue_events` (immutable, with validation triggers).
- Ledgers: `account_ledger` (NGN/USD balances through `computeAccountBalance`), the separate `international_withdrawal_ledger`, and `international_withdrawals` (0050 isolated foundation, gated off).
- Migrations: `drizzle/migrations/` up to `0050_*`, with two files numbered 0050 (known duplicate). The draft `drft_01m9ae2p4bffst14jff5hqm8fp` adds 0050–0063 and is not accepted.

Files to add:
- `src/lib/breet-client.server.ts`: shared HTTP client, env validation, timeouts, envelope parsing. `breet-crypto.functions.ts` is re-pointed to it with no behaviour change.
- `src/lib/breet-contracts.ts`: Zod schemas, documented fields only.
- `src/lib/breet-withdrawal.functions.ts`: quote, submit and status server functions.
- `src/lib/breet-conversion.functions.ts`: availability, and an intent that returns a blocked state.
- `src/routes/api/public/breet-webhook.ts`: a single canonical webhook.
- `src/lib/breet-reconcile.server.ts`: polling and verification.
- `src/components/stablecoin-withdrawal-panel.tsx`, plus wiring in `src/components/withdrawal-workspace.tsx` and the Swap UI in `src/routes/_authenticated/accounts_.actions.tsx`.
- Tests under `src/lib/*.test.ts`, with fixtures in `src/test/fixtures/breet/`.
- One new forward migration, numbered after whatever is the highest accepted migration at build time.

## B. Endpoint contracts

### B1. POST /payments/withdraw/address (buildable)

Documented request: `amount` (USD, 2 dp) **or** `cryptoAmount` (never both), `pin` (required), `walletAddress` (required), `token` (required; Fin3a allows only USDT/USDC), `network` (ERC20, BSC, SOL, TRC20 USDT only, TON USDT only, BASE USDC only, POLYGON USDC only), `externalId`. `feeLevel` is ignored for stablecoins.

Documented responses:
- 200: `{success:true, data:{id}}`.
- 400: invalid input or insufficient balance.
- 401.
- 403: IP blocked or token disabled.

Documented verification: `GET /payments/withdrawal/{id|externalId}`, returning `id, amount, originalAmount, currency, status, reference, externalId, fee, txHash?, meta{walletAddress, network, token, assetId}, reason, createdAt, updatedAt`.

Documented states: `pending`, `processing`, `completed` (txHash set), `reversed` (refunded), `rejected` (refunded).

Documented webhooks: `withdrawal.pending|processing|completed|reversed|rejected`, with header `x-webhook-secret`, plus `eventId` and `eventTime`.

Unresolved (fail closed):
- **Whether `externalId` is enforced unique.** The docs say only "your unique reference"; no idempotency guarantee is stated. Fin3a must never resubmit after an unknown outcome. It looks up by externalId instead.
- **Fee semantics.** The example shows `fee:10` against `amount:25`. Which side bears the fee depends on the "withdrawal fee bearer" setting (`/users/withdrawal-fee-bearer`). It must be read live and shown, never assumed.
- **Minimums and maximums** are not documented. Rejections are surfaced as returned.
- **Address-format validation** per network: Fin3a applies basic format checks only, and Breet's 400 is authoritative.

### B2. POST /payments/fiat-to-usd (blocked)

Documented request: `amount` (local fiat, required), plus optional `withdrawalAddressId` and `pin`. Fin3a never sends those two, because conversion and withdrawal stay separate steps.

Documented responses:
- 200: `data:{}`.
- 400: duplicate or invalid.
- 403: conversion disabled or insufficient balance.

Missing: conversion id, rate, USD received, client reference, lookup, webhook.

### B3. POST /payments/convert (blocked)

Documented request: `amount` (USD), `currency` (`ngn`|`ghs`), plus optional `bank` and `pin`. Fin3a never sends those two.

Documented responses:
- 200: `data:{}`.
- 400: includes the duplicate error "Duplicate conversion detected. Enter a different amount", which suggests amount-based dedupe rather than reference-based.

Missing: the same things as B2.

### Questions for Breet (blockers)

- B1: How is a conversion verified? We need a returned id, rate and amounts, a GET endpoint, or a webhook event. Does the duplicate guard key on amount, and for how long?
- B2: The treasury model: is the Breet NGN balance pooled business funds, and how does customer NGN get there?
- B3: Fees and markup on conversions. The 0.5% provider fee applies to crypto received. Conversion fees are unknown and must not be assumed.
- B4: Whether `externalId` is enforced as unique on withdrawals.
- B5: Sandbox behaviour for withdrawals: are payouts simulated, and is the IP allow-list enforced in sandbox?

## C. Database lifecycle (one new forward migration; no historical edits)

New tables. All have RLS on, owner SELECT only, and no client INSERT/UPDATE/DELETE. Writes go only through security-definer RPCs granted to `service_role`.

- `breet_stablecoin_withdrawals`
  - Columns: id, user_id, account_id (USD), `idempotency_key uuid` UNIQUE(user_id, key), `external_id text UNIQUE` (= Fin3a reference), token, network, wallet_address, `amount_minor bigint`, `fee_snapshot_id`, `provider_withdrawal_id UNIQUE NULL`, `environment text check in (sandbox, production)`, status, review_reason, created_at, updated_at.
  - Fin3a statuses: `reserved → submitted → provider_pending/processing → completed | released (reversed/rejected) | unknown → review`.
  - Terms are immutable after insert (trigger), the same pattern as `international_withdrawal_terms_immutable`.
- `breet_provider_events`: append-only. Columns: event_key UNIQUE (eventId, or a hash of id+status+eventTime), source (`webhook`|`poll`), provider_id, status, amount, currency, raw fields used, event_time, outcome, verified_at. A trigger rejects UPDATE/DELETE.
- `breet_conversion_intents`: created only so the blocked flow is recorded and auditable. Columns: id, user_id, direction, source currency/amount, idempotency_key, environment, `status in ('blocked_unverifiable')`. No ledger posting is possible from this table.

Ledger and funds:
- Reservation posts to `account_ledger` (kind `crypto_withdrawal`, status `pending`, USD debit) in the same transaction as the intent row. A row lock on `accounts` (`SELECT … FOR UPDATE`) plus a balance check from completed and pending debits makes this match the existing `reserve_ngn_withdrawal` semantics.
- Using the main ledger rather than a separate one avoids the known cross-path overspend gap that keeps international withdrawals off.
- Completion flips the pending entry to completed. Release on reversed or rejected posts a compensating entry. History is never edited.

Fees:
- A fee snapshot is inserted into `payment_fee_snapshots` at reserve time (service `crypto_withdrawal`, with the Fin3a fee from `fee_versions`: 1% below USD 5,000 and 0.5% at or above, deducted from the payout per owner rule). `provider_charge` is recorded as null or estimated until verified.
- On completion, `verified_provider_charge` is set from the Breet `fee` and a `revenue_events` row is written. Reversal writes a related reversal event.
- **Conflict:** the owner fee is deducted from the payout, but Breet's fee bearer may also deduct. The two must not double-charge. The UI shows both separately, and submit is blocked if the net is ≤ 0.

RPCs (security definer, `service_role` only, `search_path` pinned):
- `reserve_breet_withdrawal(_user, _key, _amount_minor, _token, _network, _address)`: idempotent on key and returns the existing row on repeat. Checks `account_blocked`, the kill switch and the country rule (USD visible).
- `mark_breet_withdrawal_submitted(_id, _provider_id)`, `mark_breet_withdrawal_unknown(_id, _reason)`.
- `apply_breet_withdrawal_evidence(_external_id, _provider_id, _status, _amount, _currency, _fee, _tx_hash, _event_key, _event_time)`. This dedupes on event_key, ignores stale event_time, never regresses a terminal state, and checks that amount, currency, address, token and network match the stored terms. A mismatch is sent to review and nothing is posted.
- `breet_payouts_live_enabled()` returns false. It is a DB-level gate, mirroring `international_payouts_live_enabled`.

## D. Server functions and routes

- All are `createServerFn` with the auth middleware. `user_id` is taken from the session and never from input. Inputs are validated with Zod (amount bounds, token/network allow-list, address regex per network, uuid idempotency key).
- Rate limit via `consume_rate_limit('breet_withdrawal')`. This needs an allowed-bucket addition in the migration.
- Secrets are server-only: `BREET_APP_ID`, `BREET_APP_SECRET`, `BREET_ENV` (strict `sandbox`|`production`, anything else fails closed), `BREET_TRANSACTION_PIN`, `BREET_WEBHOOK_SECRET`, `BREET_WITHDRAWALS_ENABLED` (env kill switch, default off).
- Submit flow:
  1. Reserve (DB).
  2. Call Breet with `externalId` = Fin3a reference and a 15 s timeout.
  3. On 200, mark submitted with `data.id`. This is **not** completed.
  4. On timeout, 5xx or a malformed response: mark `unknown`, never retry the POST, and resolve through `GET /payments/withdrawal/{externalId}`.
  5. On a definitive 4xx: release the reservation.
- Conversion functions return `{available:false, reason:"provider_verification_unavailable"}` and record a blocked intent. They never call Breet while B1 is open.

## E. Verification, webhooks and polling

- Single route `/api/public/breet-webhook`:
  - Compare the `x-webhook-secret` header in constant time.
  - Optionally check the documented source IPs, using only trusted forwarded headers.
  - Then **re-fetch** `GET /payments/withdrawal/{id}` and apply only the fetched state.
  - Respond 200 quickly. Duplicates are no-ops.
  - Trade events stay with the existing crypto-deposit work and are not handled here.
- Poller: a scheduled job every 5 min for submitted, processing and unknown rows. It uses the same verification RPC, with backoff, and escalates to review after N hours.
- Reversal or rejection after completion is not documented as possible. If it is observed, it goes to review and no automatic compensating posting is made.
- There is no conversion webhook in the docs, so there is no conversion handler.

## F. UI

- Withdraw page, USD wallet: the only method is "USDT / USDC". There is no USD bank option. The flow is: token → network (filtered by the token matrix) → address → amount → summary (Fin3a fee, provider fee as returned, net) → confirm. Status is shown in Activity.
- Swap (NGN↔USD): shows "Conversion unavailable" while B1/B2 are open. **The existing owner-rate `executeSwap` is labelled and kept as is.** The plan proposes hiding the internal fixed-rate swap from users only with owner approval (see I).
- Labels say "Rate" and do not name Breet, per owner rule.

## G. Tests (vitest; all provider HTTP mocked, network calls fail the test)

- Contract fixtures built from the OpenAPI examples, covering 200, 400, 403 and malformed `data:{}`.
- Authorization: another user's withdrawal is not readable, RPCs reject anon/authenticated callers, and the webhook rejects a wrong or missing secret.
- Insufficient funds, a blocked account, the kill switch off, the DB gate false, and an invalid `BREET_ENV`.
- Duplicate key returns the same row. **12 concurrent same-key requests** produce exactly one reservation and one provider call. 12 different-key requests against a balance that covers only k of them produce exactly k reservations, against isolated Postgres only.
- Timeout or unknown outcome means no repeat POST, resolution by externalId lookup, and a review after expiry.
- Mismatched amount, address, token, network or currency goes to review with no posting.
- Out-of-order events (completed before processing) and replayed eventIds.
- Reversed and rejected events release funds exactly once.
- Ledger invariants: the sum of postings per withdrawal is 0 or −amount, and there is never a negative balance.
- Conversions: every path returns blocked, and no fetch is made.
- The `breet-crypto.functions.ts` regression tests stay green.

## H. Rollout gates

1. Code merged with `BREET_WITHDRAWALS_ENABLED` unset and the DB gate false.
2. Sandbox: the owner adds secrets in Project Settings → Secrets, then webhook URL and secret in the Breet dashboard. The flow is run manually with sandbox credentials only.
3. Production requires all of: fixed-egress relay plus a Breet IP allow-list, the B4/B5 answers, owner sign-off, a migration that flips the DB gate, and a staging verification record per the completion rules.
4. Conversions remain blocked until Breet answers B1–B3. Then a follow-up plan follows.

## I. Conflicts and resolutions

- **Internal swap vs Breet:** `execute_currency_swap` moves balances at the Admin rate, with no provider evidence. It is not treated as a Breet conversion. Proposal: keep it running unchanged now. Once Breet conversions are verifiable, a forward migration disables new internal swaps with a DB guard. Existing records stay untouched. This needs owner approval and is not silent.
- **Migration numbering:** a duplicate 0050 exists, and the unaccepted draft holds 0050–0063. The new migration is numbered after the highest *accepted* migration at build time, with no edits to past files. If the draft is accepted first, the plan rebases on it.
- **International withdrawal foundation (0050):** this is not reused for USD stablecoin. Reusing it would inherit the unresolved separate-ledger overspend gap. The main ledger pending debit is used instead.
- **Fee double-count risk** with the Breet fee bearer: resolved by reading the setting live and disclosing both fees separately.

## Optional ideas

- Saved withdrawal addresses through Breet `/payments/wallet-addresses`. Breet allows a maximum of 3 per business user, so they would be stored in Fin3a instead.
