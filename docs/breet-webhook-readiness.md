# Breet webhook readiness (PR #106)

## Current behaviour

- Endpoint: `POST /api/public/breet-webhook`
- GET returns readiness and explicitly reports `automaticCreditEnabled: false`.
- POST validates the Breet `x-webhook-secret` using constant-time comparison.
- The source IP is accepted only from `x-breet-source-ip`, and only when it exactly matches one of Breet's published IPs:
  - `46.101.201.155`
  - `46.101.225.109`
  - `46.101.225.97`
  - `46.101.225.251`
  - `159.89.20.62`
- The hosting ingress MUST strip any client-supplied `x-breet-source-ip` header and overwrite it with the actual connecting IP. The application intentionally does not trust `x-forwarded-for` or `x-real-ip`.
- Events are size-limited, validated, stored append-only and deduplicated by `eventId`.
- Per-transaction event state uses `eventTime` monotonic ordering; equal/older events are retained as stale evidence and terminal states never regress.
- Unknown event types are durably stored as untracked evidence and acknowledged with 2xx.
- For a newly applied `trade.completed` event, the server also calls Breet's documented `GET /v1/trades/transactions/{id}` endpoint and stores the independently returned status, `walletCredited`, `passAMLCheck`, currency, amounts, address and asset as append-only verification evidence. Provider lookup failure is recorded as unavailable when possible.
- This provider lookup does not yet prove a match to a Fin3a deposit intent. No webhook event creates a ledger row, changes an account balance, creates a quote, or credits a deposit.

## Required server secrets / configuration

- `BREET_APP_ID`
- `BREET_APP_SECRET`
- `BREET_ENV=production` (only when production credentials are approved)
- `BREET_WEBHOOK_SECRET`
- `BREET_WEBHOOK_IP_HEADER_CONFIGURED=true` ONLY after the deployment ingress has been configured and verified to strip inbound `x-breet-source-ip` and set it from the real client connection.

Do not paste secret values into source control or chat. Do not enable the Breet dashboard webhook until the deployed endpoint is reachable and the trusted ingress header has been verified. If the hosting platform cannot provide this trusted header, the endpoint must remain unconfigured; do not weaken IP verification.

## Per-deposit settlement foundation

`breet_deposit_intents` binds one user, account, crypto asset, permanent Breet address and receiving currency (`NGN` or `USD`) to a single deposit intent. A partial unique index prevents multiple open intents on the same permanent address. The schema intentionally leaves quote fields empty and new intents in `awaiting_quote`: the supplied Breet API documentation does not define a quote endpoint that guarantees a conversion rate and payout amount for a deposit. Such an intent must not be shown as deposit instructions.

## Still disabled / required before crediting

1. Implement a documented Breet quote flow and create the intent only after its rate, payout, fees and expiry are confirmed and snapshotted.
2. Match a completed trade to exactly one open intent by user-owned permanent address, provider asset/network and transaction identity. Require the independently fetched Breet record to match the webhook and intent.
3. Fetch `GET /v1/trades/transactions/{id}` from Breet server-side and require `status=completed`, `walletCredited=true`, `passAMLCheck=true`, and exact matching asset, address, currency and credited amount.
4. Add a separately reviewed, service-role-only, atomic credit RPC that posts the immutable ledger entry once. It must not be called by this webhook implementation.
5. Add reconciliation and isolated database tests for duplicate deliveries, concurrent delivery, out-of-order events, terminal state, mismatch, AML failure and provider verification failure.

No live deposit, wallet credit, deployment or merge is performed by these changes.
