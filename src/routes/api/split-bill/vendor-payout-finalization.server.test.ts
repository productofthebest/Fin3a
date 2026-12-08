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
  handleVendorPayoutFinalizationPost,
  type VendorPayoutFinalizationDatabase,
} from "./vendor-payout-finalization";

const attemptId = "62000000-0000-4000-8000-000000000001";
const preparationId = "62000000-0000-4000-8000-000000000002";
const billId = "62000000-0000-4000-8000-000000000003";
const settlementId = "62000000-0000-4000-8000-000000000004";
const beneficiaryId = "62000000-0000-4000-8000-000000000005";
const providerReference = "F3SV-62000000000040008000000000000006";
const transferId = "qa-transfer-verified";

const rows: Record<string, Record<string, unknown>> = {
  split_bill_vendor_payout_attempts: {
    id: attemptId, preparation_id: preparationId, status: "successful",
    provider_reference: providerReference, provider_transfer_id: transferId,
    successful_at: "2026-12-07T20:00:00Z",
  },
  split_bill_vendor_payout_preparations: {
    id: preparationId, bill_id: billId, settlement_id: settlementId,
    beneficiary_id: beneficiaryId, amount: 1250, currency: "NGN", prepared_by: "creator-1",
  },
  split_bills: {
    id: billId, creator_id: "creator-1", total_amount: 1250, currency: "NGN",
    status: "open", settlement_mode: "ngn_vendor", settlement_status: "funded",
  },
  split_bill_settlements: {
    id: settlementId, bill_id: billId, status: "funded", currency: "NGN",
    expected_amount: 1250, collected_amount: 1250, vendor_beneficiary_id: beneficiaryId,
    payout_reference: null, provider_transfer_id: null, completed_at: null,
  },
};

const database = {
  from: mocks.from,
  rpc: mocks.rpc,
} as unknown as VendorPayoutFinalizationDatabase;

function query(data: unknown, error: unknown = null) {
  const q = {
    select: vi.fn(() => q),
    eq: vi.fn(() => q),
    maybeSingle: vi.fn(async () => ({ data: data ? structuredClone(data) : null, error })),
  };
  return q;
}

function request(body: unknown = { attemptId }) {
  return new Request("http://localhost/api/split-bill/vendor-payout-finalization", {
    method: "POST",
    headers: { authorization: "Bearer test.jwt.token", "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function resetRows() {
  for (const [table, row] of Object.entries({
    split_bill_vendor_payout_attempts: {
      id: attemptId, preparation_id: preparationId, status: "successful",
      provider_reference: providerReference, provider_transfer_id: transferId,
      successful_at: "2026-12-07T20:00:00Z",
    },
    split_bill_vendor_payout_preparations: {
      id: preparationId, bill_id: billId, settlement_id: settlementId,
      beneficiary_id: beneficiaryId, amount: 1250, currency: "NGN", prepared_by: "creator-1",
    },
    split_bills: {
      id: billId, creator_id: "creator-1", total_amount: 1250, currency: "NGN",
      status: "open", settlement_mode: "ngn_vendor", settlement_status: "funded",
    },
    split_bill_settlements: {
      id: settlementId, bill_id: billId, status: "funded", currency: "NGN",
      expected_amount: 1250, collected_amount: 1250, vendor_beneficiary_id: beneficiaryId,
      payout_reference: null, provider_transfer_id: null, completed_at: null,
    },
  })) rows[table] = row;
}

describe("POST /api/split-bill/vendor-payout-finalization", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    resetRows();
    mocks.verifyBearer.mockResolvedValue({ userId: "creator-1", supabase: {} });
    mocks.from.mockImplementation((table: string) => query(rows[table]));
    mocks.rpc.mockResolvedValue({
      data: { status: "completed", settlement_id: settlementId, attempt_id: attemptId },
      error: null,
    });
  });

  it("rejects unauthenticated callers before database access", async () => {
    mocks.verifyBearer.mockResolvedValue({
      error: Response.json({ error: "unauthorized" }, { status: 401 }),
    });
    const response = await handleVendorPayoutFinalizationPost(request(), database);
    expect(response.status).toBe(401);
    expect(mocks.from).not.toHaveBeenCalled();
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("requires a valid attempt UUID", async () => {
    const response = await handleVendorPayoutFinalizationPost(request({ attemptId: "not-a-uuid" }), database);
    expect(response.status).toBe(400);
    expect(mocks.from).not.toHaveBeenCalled();
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("returns not found for an unknown attempt", async () => {
    mocks.from.mockImplementation((table: string) => query(
      table === "split_bill_vendor_payout_attempts" ? null : rows[table],
    ));
    const response = await handleVendorPayoutFinalizationPost(request(), database);
    expect(response.status).toBe(404);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("allows only the bill creator who prepared the payout", async () => {
    mocks.verifyBearer.mockResolvedValue({ userId: "different-user", supabase: {} });
    const response = await handleVendorPayoutFinalizationPost(request(), database);
    expect(response.status).toBe(403);
    expect(mocks.rpc).not.toHaveBeenCalled();

    mocks.verifyBearer.mockResolvedValue({ userId: "creator-1", supabase: {} });
    mocks.from.mockImplementation((table: string) => query(
      table === "split_bill_vendor_payout_preparations"
        ? { ...rows[table], prepared_by: "different-user" }
        : rows[table],
    ));
    const preparedByOther = await handleVendorPayoutFinalizationPost(request(), database);
    expect(preparedByOther.status).toBe(403);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("refuses attempts without persisted successful provider evidence", async () => {
    mocks.from.mockImplementation((table: string) => query(
      table === "split_bill_vendor_payout_attempts"
        ? { ...rows[table], status: "pending", successful_at: null }
        : rows[table],
    ));
    const response = await handleVendorPayoutFinalizationPost(request(), database);
    expect(response.status).toBe(409);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("rejects mismatched bill, settlement, beneficiary, currency, or amount relationships", async () => {
    const mutations = [
      { table: "split_bill_settlements", patch: { bill_id: "62000000-0000-4000-8000-000000000099" } },
      { table: "split_bill_settlements", patch: { vendor_beneficiary_id: "62000000-0000-4000-8000-000000000099" } },
      { table: "split_bill_vendor_payout_preparations", patch: { currency: "USD" } },
      { table: "split_bill_settlements", patch: { collected_amount: 1249 } },
      { table: "split_bills", patch: { total_amount: 1249 } },
    ];
    for (const mutation of mutations) {
      mocks.from.mockImplementation((table: string) => query(
        table === mutation.table ? { ...rows[table], ...mutation.patch } : rows[table],
      ));
      const response = await handleVendorPayoutFinalizationPost(request(), database);
      expect(response.status).toBe(409);
      expect(mocks.rpc).not.toHaveBeenCalled();
    }
  });

  it("calls only the guarded database finalizer and returns a minimal success response", async () => {
    const response = await handleVendorPayoutFinalizationPost(request(), database);
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(mocks.rpc).toHaveBeenCalledTimes(1);
    expect(mocks.rpc).toHaveBeenCalledWith("finalize_ngn_vendor_split_settlement", {
      _settlement_id: settlementId,
      _attempt_id: attemptId,
    });
    expect(await response.json()).toEqual({
      finalization: { settlementId, attemptId, status: "completed", duplicate: false },
    });
  });

  it("does not expose database errors or claim completion when the guarded RPC fails", async () => {
    mocks.rpc.mockResolvedValue({ data: null, error: { message: "sensitive database internals" } });
    const response = await handleVendorPayoutFinalizationPost(request(), database);
    expect(response.status).toBe(409);
    expect(JSON.stringify(await response.json())).not.toContain("sensitive database internals");
  });

  it("refuses a completed RPC response that identifies a different settlement or attempt", async () => {
    mocks.rpc.mockResolvedValue({
      data: {
        status: "completed",
        settlement_id: "62000000-0000-4000-8000-000000000099",
        attempt_id: "62000000-0000-4000-8000-000000000098",
      },
      error: null,
    });

    const response = await handleVendorPayoutFinalizationPost(request(), database);

    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({
      error: "The guarded vendor settlement finalization could not be confirmed.",
    });
    expect(rows.split_bill_settlements.status).toBe("funded");
    expect(rows.split_bills.settlement_status).toBe("funded");
  });

  it("returns an idempotent success only when settlement and bill already match this attempt", async () => {
    rows.split_bill_vendor_payout_attempts.status = "successful";
    rows.split_bill_settlements.status = "completed";
    rows.split_bill_settlements.payout_reference = providerReference;
    rows.split_bill_settlements.provider_transfer_id = transferId;
    rows.split_bill_settlements.completed_at = "2026-12-07T20:01:00Z";
    rows.split_bills.settlement_status = "completed";
    const response = await handleVendorPayoutFinalizationPost(request(), database);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      finalization: { settlementId, attemptId, status: "completed", duplicate: true },
    });
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("accepts concurrent API requests only after one guarded winner is confirmed by a fresh read", async () => {
    let rpcCalls = 0;
    let winnerChosen = false;
    let releaseBarrier!: () => void;
    const barrier = new Promise<void>((resolve) => {
      releaseBarrier = resolve;
    });

    mocks.rpc.mockImplementation(async () => {
      rpcCalls += 1;
      if (rpcCalls === 2) releaseBarrier();
      await barrier;

      if (!winnerChosen) {
        winnerChosen = true;
        rows.split_bill_settlements.status = "completed";
        rows.split_bill_settlements.payout_reference = providerReference;
        rows.split_bill_settlements.provider_transfer_id = transferId;
        rows.split_bill_settlements.completed_at = "2026-12-07T20:01:00Z";
        rows.split_bills.settlement_status = "completed";
        return { data: { status: "completed" }, error: null };
      }
      return { data: null, error: { message: "row already finalized" } };
    });

    const responses = await Promise.all([
      handleVendorPayoutFinalizationPost(request(), database),
      handleVendorPayoutFinalizationPost(request(), database),
    ]);

    expect(rpcCalls).toBe(2);
    expect(responses.map((response) => response.status)).toEqual([200, 200]);
    const payloads = await Promise.all(responses.map((response) => response.json()));
    expect(payloads.every((payload) => payload.finalization.status === "completed")).toBe(true);
    expect(payloads.filter((payload) => payload.finalization.duplicate === false)).toHaveLength(1);
    expect(payloads.filter((payload) => payload.finalization.duplicate === true)).toHaveLength(1);
    expect(mocks.from).toHaveBeenCalledWith("split_bill_settlements");
    expect(mocks.from).toHaveBeenCalledWith("split_bills");
  });
});
