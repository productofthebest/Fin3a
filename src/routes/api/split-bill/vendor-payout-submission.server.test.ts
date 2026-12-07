// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  verifyBearer: vi.fn(),
  from: vi.fn(),
  rpc: vi.fn(),
}));
vi.mock("@/lib/api-auth.server", () => ({
  verifyBearer: mocks.verifyBearer,
  jsonError: (status: number, error: string) => Response.json({ error }, { status }),
}));

import {
  handleVendorPayoutSubmissionPost,
  handleVendorPayoutReconciliationPost,
  type VendorPayoutSubmissionDatabase,
} from "./vendor-payout-submission";
import type { VendorSettlementProvider } from "@/lib/vendor-settlement-provider.server";

const preparationId = "61000000-0000-4000-8000-000000000001";
const billId = "61000000-0000-4000-8000-000000000002";
const settlementId = "61000000-0000-4000-8000-000000000003";
const beneficiaryId = "61000000-0000-4000-8000-000000000004";
const attemptId = "61000000-0000-4000-8000-000000000005";
const reference = "F3SV-61000000000040008000000000000006";

const rows: Record<string, unknown> = {
  split_bill_vendor_payout_preparations: {
    id: preparationId, bill_id: billId, settlement_id: settlementId,
    beneficiary_id: beneficiaryId, payout_reference: "F3SV-61000000000040008000000000000007",
    amount: 1250, currency: "NGN", prepared_by: "creator-1",
  },
  split_bills: {
    id: billId, creator_id: "creator-1", settlement_mode: "ngn_vendor",
    currency: "NGN", status: "open", settlement_status: "funded",
  },
  split_bill_settlements: {
    id: settlementId, bill_id: billId, status: "funded", currency: "NGN",
    expected_amount: 1250, vendor_beneficiary_id: beneficiaryId,
  },
  split_bill_vendor_beneficiaries: {
    id: beneficiaryId, bill_id: billId, created_by: "creator-1",
    verification_status: "verified", verified_at: "2026-12-07T00:00:00Z",
  },
};

function query(data: unknown) {
  const q = {
    select: vi.fn(() => q),
    eq: vi.fn(() => q),
    maybeSingle: vi.fn(async () => ({ data, error: null })),
  };
  return q;
}
const database = {
  from: mocks.from,
  rpc: mocks.rpc,
} as unknown as VendorPayoutSubmissionDatabase;

function request() {
  return new Request("http://localhost/api/split-bill/vendor-payout-submission", {
    method: "POST",
    headers: {
      authorization: "Bearer test.jwt.token",
      "content-type": "application/json",
      "idempotency-key": "qa-vendor-payout-submit-0001",
    },
    body: JSON.stringify({ preparationId }),
  });
}
const provider = (submit: VendorSettlementProvider["submit"]): VendorSettlementProvider => ({
  enabled: true,
  submit,
});

describe("POST /api/split-bill/vendor-payout-submission", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.verifyBearer.mockResolvedValue({ userId: "creator-1", supabase: {} });
    mocks.from.mockImplementation((table: string) => query(rows[table]));
    mocks.rpc.mockImplementation(async (name: string) => name === "create_ngn_vendor_payout_attempt"
      ? { data: { status: "created", attempt_id: attemptId, attempt_status: "queued", provider_reference: reference }, error: null }
      : { data: { status: "ok" }, error: null });
  });

  it("rejects unauthenticated callers before database access", async () => {
    mocks.verifyBearer.mockResolvedValue({ error: Response.json({ error: "unauthorized" }, { status: 401 }) });
    const response = await handleVendorPayoutSubmissionPost(request(), database, provider(vi.fn()));
    expect(response.status).toBe(401);
    expect(mocks.from).not.toHaveBeenCalled();
  });

  it("rejects non-creators and missing preparations", async () => {
    mocks.from.mockImplementation((table: string) =>
      query(table === "split_bill_vendor_payout_preparations" ? null : rows[table]));
    const missing = await handleVendorPayoutSubmissionPost(request(), database, provider(vi.fn()));
    expect(missing.status).toBe(404);

    mocks.from.mockImplementation((table: string) =>
      query(table === "split_bills" ? { ...(rows["split_bills"] as object), creator_id: "other-user" } : rows[table]));
    const forbidden = await handleVendorPayoutSubmissionPost(request(), database, provider(vi.fn()));
    expect(forbidden.status).toBe(403);
  });

  it("never invokes a disabled production provider or creates an attempt", async () => {
    const disabled: VendorSettlementProvider = { enabled: false, submit: vi.fn() };
    const response = await handleVendorPayoutSubmissionPost(request(), database, disabled);
    expect(response.status).toBe(503);
    expect(mocks.rpc).not.toHaveBeenCalled();
    expect(disabled.submit).not.toHaveBeenCalled();
  });

  it("records a verified mock success without exposing beneficiary details", async () => {
    const mockSubmit = vi.fn().mockResolvedValue({
      outcome: "successful", providerReference: reference, currency: "NGN",
      amount: 1250, transferId: "mock-transfer-001",
    });
    const response = await handleVendorPayoutSubmissionPost(request(), database, provider(mockSubmit));
    expect(response.status).toBe(200);
    const payload = await response.json();
    expect(payload).toEqual({ attempt: { id: attemptId, status: "successful" } });
    expect(mockSubmit).toHaveBeenCalledWith({
      providerReference: reference, amount: 1250, currency: "NGN", beneficiaryId,
    });
    expect(mocks.rpc).toHaveBeenCalledTimes(3);
    const serialized = JSON.stringify(payload);
    expect(serialized).not.toContain(beneficiaryId);
    expect(serialized).not.toContain("0123456789");
  });

  it("records timeout and mismatched provider evidence as unknown, never successful", async () => {
    const timedOut = provider(vi.fn().mockRejectedValue(new Error("socket timeout")));
    const timeoutResponse = await handleVendorPayoutSubmissionPost(request(), database, timedOut);
    expect(timeoutResponse.status).toBe(202);
    expect(await timeoutResponse.json()).toEqual({ attempt: { id: attemptId, status: "unknown" } });

    mocks.rpc.mockClear();
    mocks.rpc.mockImplementation(async (name: string) => name === "create_ngn_vendor_payout_attempt"
      ? { data: { status: "created", attempt_id: attemptId, attempt_status: "queued", provider_reference: reference }, error: null }
      : { data: { status: "ok" }, error: null });
    const mismatched = provider(vi.fn().mockResolvedValue({
      outcome: "successful", providerReference: "F3SV-wrong-reference",
      currency: "USD", amount: 1251, transferId: "mock-transfer-002",
    }));
    const mismatchResponse = await handleVendorPayoutSubmissionPost(request(), database, mismatched);
    expect(mismatchResponse.status).toBe(202);
    expect(await mismatchResponse.json()).toEqual({ attempt: { id: attemptId, status: "unknown" } });
  });

  it("reconciles an unknown attempt using its original reference without resubmitting", async () => {
    mocks.from.mockImplementation((table: string) => query(
      table === "split_bill_vendor_payout_attempts"
        ? { id: attemptId, preparation_id: preparationId, provider_reference: reference, status: "unknown" }
        : rows[table],
    ));
    const reconcile = vi.fn().mockResolvedValue({
      outcome: "successful", providerReference: reference, currency: "NGN",
      amount: 1250, transferId: "mock-reconciled-transfer",
    });
    const mockProvider: VendorSettlementProvider = {
      enabled: true, submit: vi.fn(), reconcile,
    };
    const response = await handleVendorPayoutReconciliationPost(
      new Request("http://localhost/api/split-bill/vendor-payout-reconciliation", {
        method: "POST",
        headers: { authorization: "Bearer test.jwt.token", "content-type": "application/json" },
        body: JSON.stringify({ attemptId }),
      }),
      database,
      mockProvider,
    );
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ attempt: { id: attemptId, status: "successful" } });
    expect(reconcile).toHaveBeenCalledWith({ providerReference: reference });
    expect(mockProvider.submit).not.toHaveBeenCalled();
    expect(mocks.rpc).toHaveBeenCalledTimes(1);
    expect((mocks.rpc.mock.calls[0] as [string, Record<string, unknown>])[1]).toMatchObject({
      _attempt_id: attemptId, _next_status: "successful", _reconciliation: true,
      _provider_reference: reference, _currency: "NGN", _amount: 1250,
    });
  });


  it("never reports a provider outcome when its database transition fails", async () => {
    const outcomes = [
      { outcome: "rejected", errorCode: "BANK_REJECTED" },
      { outcome: "pending" },
      { outcome: "unknown", errorCode: "PROVIDER_OUTCOME_UNKNOWN" },
    ] as const;

    for (const outcome of outcomes) {
      mocks.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
        if (name === "create_ngn_vendor_payout_attempt") {
          return { data: { status: "created", attempt_id: attemptId, attempt_status: "queued", provider_reference: reference }, error: null };
        }
        if (args["_next_status"] === "submitting") return { data: { status: "submitting" }, error: null };
        return { data: null, error: { message: "simulated database write failure" } };
      });

      const response = await handleVendorPayoutSubmissionPost(
        request(),
        database,
        provider(vi.fn().mockResolvedValue(outcome)),
      );
      expect(response.status).toBe(503);
      expect(JSON.stringify(await response.json())).not.toContain("simulated database write failure");
    }
  });

  it("records a definitive provider rejection as failed", async () => {
    const mockSubmit = vi.fn().mockResolvedValue({ outcome: "rejected", errorCode: "BANK_REJECTED" });
    const response = await handleVendorPayoutSubmissionPost(request(), database, provider(mockSubmit));
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({
      attempt: { id: attemptId, status: "failed", errorCode: "BANK_REJECTED" },
    });
  });

  it("allows only one provider invocation across concurrent requests", async () => {
    let attemptCreated = false;
    let submittingClaimed = false;
    mocks.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "create_ngn_vendor_payout_attempt") {
        if (!attemptCreated) {
          attemptCreated = true;
          return { data: { status: "created", attempt_id: attemptId, attempt_status: "queued", provider_reference: reference }, error: null };
        }
        return { data: { status: "existing", attempt_id: attemptId, attempt_status: "queued", provider_reference: reference }, error: null };
      }
      if (args["_next_status"] === "submitting") {
        if (submittingClaimed) return { data: null, error: { message: "already claimed" } };
        submittingClaimed = true;
      }
      return { data: { status: "ok" }, error: null };
    });
    const mockSubmit = vi.fn().mockResolvedValue({
      outcome: "successful", providerReference: reference, currency: "NGN",
      amount: 1250, transferId: "mock-concurrent-transfer",
    });
    const mockProvider = provider(mockSubmit);
    const responses = await Promise.all(
      Array.from({ length: 12 }, () => handleVendorPayoutSubmissionPost(request(), database, mockProvider)),
    );
    expect(mockSubmit).toHaveBeenCalledTimes(1);
    expect(responses.every(response => [200, 202].includes(response.status))).toBe(true);
  });

  it("rejects a beneficiary that no longer matches the immutable preparation", async () => {
    mocks.from.mockImplementation((table: string) => query(
      table === "split_bill_vendor_beneficiaries"
        ? { ...(rows[table] as object), verification_status: "pending" }
        : rows[table],
    ));
    const mockSubmit = vi.fn();
    const response = await handleVendorPayoutSubmissionPost(request(), database, provider(mockSubmit));
    expect(response.status).toBe(409);
    expect(mocks.rpc).not.toHaveBeenCalled();
    expect(mockSubmit).not.toHaveBeenCalled();
  });


  it("treats a malformed provider success payload as unknown", async () => {
    const malformed = provider(vi.fn().mockResolvedValue({
      outcome: "successful", providerReference: reference, currency: "NGN", amount: 1250,
    } as never));
    const response = await handleVendorPayoutSubmissionPost(request(), database, malformed);
    expect(response.status).toBe(202);
    expect(await response.json()).toEqual({ attempt: { id: attemptId, status: "unknown" } });
  });

});
