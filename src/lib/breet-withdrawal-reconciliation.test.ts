import { describe, expect, it } from "vitest";
import { reconcileBreetWithdrawal } from "./breet-withdrawal-reconciliation";
import type { BreetWithdrawalLookup } from "./breet-withdrawal-contract";

const expected = {
  externalId: "F3C-12345678-1234-1234-1234-123456789012",
  requestedAmountMinor: 1000n,
  walletAddress: "0x1234567890123456789012345678901234567890",
  token: "USDC" as const,
  network: "BASE",
};

function lookup(overrides: Partial<BreetWithdrawalLookup> = {}): BreetWithdrawalLookup {
  return {
    id: "697251ed397a53d0cb7b228b",
    amount: 10.1,
    originalAmount: 10,
    payoutAmount: 10,
    currency: "usd",
    status: "completed",
    reference: "697251ed397a53d0cb7b228b",
    externalId: expected.externalId,
    fee: 0.1,
    txHash: "0xabc123",
    meta: {
      walletAddress: expected.walletAddress,
      network: expected.network,
      token: expected.token,
      type: "address",
      feeBearer: "business",
    },
    ...overrides,
  };
}

describe("Breet withdrawal evidence reconciliation", () => {
  it("verifies business-borne fees: Breet debit is original plus fee, payout is original", () => {
    const result = reconcileBreetWithdrawal(lookup(), expected);
    expect(result.verified).toBe(true);
    if (result.verified) {
      expect(result.providerDebitedMinor).toBe(1010n);
      expect(result.recipientPayoutMinor).toBe(1000n);
      expect(result.providerFeeMinor).toBe(10n);
      expect(result.feeBearer).toBe("business");
    }
  });

  it("verifies user-borne fees: Breet debit is original, payout is original less fee", () => {
    const result = reconcileBreetWithdrawal(lookup({
      amount: 10,
      payoutAmount: 9.9,
      meta: { ...lookup().meta, feeBearer: "user" },
    }), expected);
    expect(result.verified).toBe(true);
    if (result.verified) {
      expect(result.providerDebitedMinor).toBe(1000n);
      expect(result.recipientPayoutMinor).toBe(990n);
    }
  });

  it("fails closed when fee bearer is absent", () => {
    const result = reconcileBreetWithdrawal(lookup({
      meta: { ...lookup().meta, feeBearer: undefined },
    }), expected);
    expect(result).toMatchObject({ verified: false, reason: "Breet fee bearer is absent from independently fetched evidence" });
  });

  it("fails closed when payoutAmount is absent from the lookup response", () => {
    const { payoutAmount: _omitted, ...data } = lookup();
    const result = reconcileBreetWithdrawal(data, expected);
    expect(result).toMatchObject({ verified: false, reason: "Breet payoutAmount is absent from independently fetched evidence" });
  });

  it("rejects provider reference, amount and destination mismatches", () => {
    expect(reconcileBreetWithdrawal(lookup({ reference: "different" }), expected).verified).toBe(false);
    expect(reconcileBreetWithdrawal(lookup({ originalAmount: 9.99 }), expected).verified).toBe(false);
    expect(reconcileBreetWithdrawal(lookup({ meta: { ...lookup().meta, walletAddress: "different" } }), expected).verified).toBe(false);
  });

  it("rejects provider monetary precision below cents instead of rounding evidence", () => {
    const result = reconcileBreetWithdrawal(lookup({ originalAmount: 10.001 }), expected);
    expect(result).toMatchObject({
      verified: false,
      reason: "original requested amount mismatch or unsupported precision",
    });
  });

  it("requires a transaction hash before treating a completed withdrawal as verified", () => {
    const result = reconcileBreetWithdrawal(lookup({ txHash: undefined }), expected);
    expect(result).toMatchObject({ verified: false, reason: "completed withdrawal has no blockchain transaction hash" });
  });
});
