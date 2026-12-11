import { minorUnits } from "./transaction-fees";
import type { BreetWithdrawalLookup } from "./breet-withdrawal-contract";

export type ExpectedBreetWithdrawal = {
  externalId: string;
  requestedAmountMinor: bigint;
  walletAddress: string;
  token: "USDT" | "USDC";
  network: string;
};

export type BreetWithdrawalReconciliation =
  | { verified: true; status: BreetWithdrawalLookup["status"]; providerDebitedMinor: bigint; recipientPayoutMinor: bigint; providerFeeMinor: bigint; feeBearer: "user" | "business"; txHash: string | null }
  | { verified: false; reason: string };

const toMinor = (value: number) => minorUnits(value.toFixed(2));

/**
 * Reconciles all three Breet amount fields. The lookup endpoint's example
 * omits payoutAmount and meta.feeBearer, so such a response is deliberately
 * insufficient to finalize a customer ledger entry.
 */
export function reconcileBreetWithdrawal(
  actual: BreetWithdrawalLookup,
  expected: ExpectedBreetWithdrawal,
): BreetWithdrawalReconciliation {
  if (actual.externalId !== expected.externalId) return { verified: false, reason: "external reference mismatch" };
  if (actual.reference !== actual.id) return { verified: false, reason: "provider reference mismatch" };
  if (actual.currency !== "usd") return { verified: false, reason: "currency mismatch" };
  if (actual.originalAmount <= 0 || toMinor(actual.originalAmount) !== expected.requestedAmountMinor) {
    return { verified: false, reason: "original requested amount mismatch" };
  }
  if (actual.meta.walletAddress !== expected.walletAddress
    || actual.meta.token !== expected.token
    || actual.meta.network !== expected.network
    || actual.meta.type !== "address") {
    return { verified: false, reason: "withdrawal destination mismatch" };
  }
  const feeBearer = actual.meta.feeBearer;
  if (!feeBearer) return { verified: false, reason: "Breet fee bearer is absent from independently fetched evidence" };
  if (actual.payoutAmount === undefined) {
    return { verified: false, reason: "Breet payoutAmount is absent from independently fetched evidence" };
  }

  const originalMinor = toMinor(actual.originalAmount);
  const feeMinor = toMinor(actual.fee);
  const expectedDebited = feeBearer === "business" ? originalMinor + feeMinor : originalMinor;
  const expectedPayout = feeBearer === "user" ? originalMinor - feeMinor : originalMinor;
  const debitedMinor = toMinor(actual.amount);
  const payoutMinor = toMinor(actual.payoutAmount);

  if (debitedMinor !== expectedDebited) return { verified: false, reason: "Breet total debit does not match fee-bearer calculation" };
  if (payoutMinor !== expectedPayout) return { verified: false, reason: "Breet recipient payout does not match fee-bearer calculation" };
  if (expectedPayout <= 0n) return { verified: false, reason: "provider fee leaves no positive recipient payout" };
  if (actual.status === "completed" && (!actual.txHash || actual.txHash.trim().length === 0)) {
    return { verified: false, reason: "completed withdrawal has no blockchain transaction hash" };
  }

  return {
    verified: true,
    status: actual.status,
    providerDebitedMinor: debitedMinor,
    recipientPayoutMinor: payoutMinor,
    providerFeeMinor: feeMinor,
    feeBearer,
    txHash: actual.txHash ?? null,
  };
}
