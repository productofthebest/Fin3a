# Breet integration verification — 19 December 2026

Status: verified documentation contract and implementation blockers. This document does not enable provider calls, migrations, customer credits, swaps, or withdrawals.

## CI
- Latest PR CI run #309 (run ID 50495137818) completed successfully on branch head 70af3fb8a4f2c3ba697710a74bf6b025375e0e76.
- Test suite, integration lint, withdrawal formatting, and production build all passed.
- The branch was synchronized with main in a two-parent merge commit after verifying that all four files changed on main since the merge base were already present on the feature branch. The current branch is now zero commits behind main.

## Verified Breet crypto deposit contract
Official Breet Webhooks documentation:
- Deposit events: trade.pending, trade.completed, trade.flagged, trade.deleted.
- Event identity/order: eventId is stable across retries; eventTime orders events per transaction. Delivery is at least once and may be out of order. Deduplicate by eventId; discard stale/equal eventTime; never regress terminal completed/deleted states.
- Authentication: x-webhook-secret header compared to the configured secret; Breet also publishes source IPs that should be allow-listed:
  - 46.101.201.155
  - 46.101.225.109
  - 46.101.225.97
  - 46.101.225.251
  - 159.89.20.62
- Recommended verification: validate source IP and secret, then independently fetch GET /trades/transactions/{id} before taking action.
- trade.completed includes amountCredited, currency (USD/NGN/GHS), amountInUSD, feeAmountInUsd, feePercentage, rate, flagFeeUSD, txHash, destinationAddress, destinationDescription, eventId and eventTime. amountCredited is the amount credited to the Breet wallet after any prior flagged-deposit resolution fee.
- trade.flagged does not credit. trade.deleted is terminal and does not credit.
- GET /trades/transactions/{id} returns transaction status, walletCredited, currency, amountReceived, feeAmount and other transaction evidence.
- Breet's live deposit asset catalogue is GET /trades/assets; use it rather than a hardcoded generic ticker allow-list.
- Wallet address generation is POST /trades/sell/assets/{id}/generate-address. It accepts a required unique label and optional bankId/accountNumber/narration/autoSettlement. The published request has no receiving-currency field.
- Breet's GET /users/fetch-integration returns pooled fiatWallets balances, per-asset cryptoWallets currency, platformFeePercent, withdrawalFee and withdrawalFeeBearer.

## Fee and crediting rules
- Do not deduct Breet's platform fee a second time if amountCredited is already the net amount credited to the Breet wallet.
- Persist the provider's actual feeAmountInUsd / feePercentage as evidence; reconcile the currency and amount against the independently fetched transaction record and sandbox evidence before using it in the customer's final credit calculation.
- Fin3a markup is a separate customer charge and must be calculated from the approved settlement basis, snapshotted, and posted in the same database transaction as the customer credit.
- A completed webhook alone must not be enough if the independently fetched transaction does not prove the same transaction, completed state, walletCredited=true, receiving currency, destination address/label and amount.
- Do not credit trade.pending, trade.flagged, trade.deleted, unknown assets, unsupported currencies, or events with mismatched/unverifiable evidence.

## Critical blockers before customer credits
1. Per-deposit NGN/USD selection: the documented address-generation request has no currency selector. The account-level integration response shows currencies on Breet crypto wallets, but the public contract does not establish that Fin3a can choose NGN or USD independently for each customer deposit address. Obtain written Breet confirmation and sandbox examples before designing the immutable per-address currency binding.
2. Provider evidence mapping: obtain real sandbox examples for both NGN and USD completed deposits and compare webhook amountCredited/feeAmountInUsd with GET /trades/transactions/{id} amountReceived/feeAmount/walletCredited. Confirm the exact net/gross meanings, precision and FX-rate fields. Do not infer equivalence from field names.
3. Trusted source IP: deploy behind a known trusted edge and identify the platform-controlled client-IP header. Never trust arbitrary x-forwarded-for supplied by the caller. Fail closed if the runtime cannot establish the source IP safely.
4. Credentials and webhook configuration: verify actual sandbox App ID/secret, webhook secret, registered URL, subscribed event types, and environment using server-side secrets. Key presence is not proof of connectivity.
5. Atomic deposit posting: implement an append-only provider-event table and deposit lifecycle table, plus a service-role-only security-definer RPC. In one DB transaction: dedupe eventId, lock the deposit/account, validate immutable user/asset/address/currency binding and event order, insert the fee snapshot, insert exactly one customer ledger credit for the net amount, and mark the event applied. Any failure must roll back the entire posting. Add isolated PostgreSQL tests for duplicate/concurrent events, event reordering, insufficient/missing account, amount/currency mismatch, unsupported precision, and rollback.
6. Pooled treasury: Breet balances are business-level pools, not per-Fin3a-user segregated balances. Reconcile each Breet currency wallet against aggregate customer liabilities, pending provider withdrawals, reservations and a safety buffer. A read-only balance snapshot does not reserve funds. A database-wide per-currency lock and treasury reservation ledger are required before any Breet-funded withdrawal or conversion. External/manual Breet balance movements must trigger reconciliation and a stop condition.

## Fiat conversion endpoints remain blocked
- POST /payments/fiat-to-usd and POST /payments/convert are documented, but the published success response contains data: {}.
- No conversion ID, client reference, rate/amount result, GET lookup, or conversion webhook is documented in the public contract reviewed here.
- Do not submit a conversion request and assume success or create customer ledger entries from HTTP 200.
- Breet must provide a verifiable conversion result contract, duplicate/idempotency semantics, and a settlement/reconciliation path.

## Next implementation order
1. Confirm per-address currency capability and exact sandbox transaction evidence with Breet.
2. Implement authenticated deposit webhook intake and append-only event storage using the documented secret/IP checks, trusted edge IP source, and independent transaction fetch.
3. Implement the atomic deposit-credit RPC and isolated PostgreSQL concurrency/rollback tests.
4. Implement pooled treasury liabilities/reservations/reconciliation and fail-closed global payout gates.
5. Only after these pass, revisit conversion endpoint integration and end-to-end sandbox tests.

## Safety state
- No migration has been applied.
- No live provider request or money movement has been performed in this work.
- Breet withdrawals and NGN/USD conversion confirmation remain disabled.
- PR #111 remains draft and must not be merged until the outstanding evidence, database, treasury, ancestry and sandbox gates are closed.
