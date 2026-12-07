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
  handleVendorPayoutPreparationPost,
  type PayoutPreparationDatabase,
} from "./vendor-payout-preparation";

const database = {
  from: mocks.from,
  rpc: mocks.rpc,
} as unknown as PayoutPreparationDatabase;

const billId = "35000000-0000-4000-8000-000000000010";
const preparationId = "45000000-0000-4000-8000-000000000010";
const bill = {
  id: billId,
  creator_id: "creator-1",
  total_amount: 2500,
  currency: "NGN",
  status: "open",
  settlement_mode: "ngn_vendor",
  settlement_status: "funded",
};

function request(body: unknown = { billId }, idempotencyKey = "vendor-payout-request-0001") {
  return new Request("http://localhost/api/split-bill/vendor-payout-preparation", {
    method: "POST",
    headers: {
      authorization: "Bearer test.jwt.token",
      "content-type": "application/json",
      "idempotency-key": idempotencyKey,
    },
    body: JSON.stringify(body),
  });
}

function billQuery(data: unknown, error: unknown = null) {
  const query = {
    select: vi.fn(() => query),
    eq: vi.fn(() => query),
    maybeSingle: vi.fn(async () => ({ data, error })),
  };
  return query;
}

describe("POST /api/split-bill/vendor-payout-preparation", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.verifyBearer.mockResolvedValue({ userId: "creator-1", supabase: {} });
    mocks.from.mockImplementation(() => billQuery(bill));
    mocks.rpc.mockResolvedValue({
      data: {
        status: "prepared",
        preparation_id: preparationId,
        payout_reference: "F3SV-45000000-0000-4000-8000-000000000010",
        duplicate: false,
      },
      error: null,
    });
  });

  it("rejects unauthenticated requests before database access", async () => {
    mocks.verifyBearer.mockResolvedValue({
      error: Response.json({ error: "unauthorized" }, { status: 401 }),
    });
    const response = await handleVendorPayoutPreparationPost(request(), database);
    expect(response.status).toBe(401);
    expect(mocks.from).not.toHaveBeenCalled();
  });

  it("requires a valid bill ID and idempotency key", async () => {
    const invalidBill = await handleVendorPayoutPreparationPost(
      request({ billId: "not-a-uuid" }),
      database,
    );
    expect(invalidBill.status).toBe(400);
    const invalidKey = await handleVendorPayoutPreparationPost(request({ billId }, "short"), database);
    expect(invalidKey.status).toBe(400);
    expect(mocks.from).not.toHaveBeenCalled();
  });

  it("allows only the creator of an eligible NGN vendor bill", async () => {
    mocks.from.mockReturnValue(billQuery({ ...bill, creator_id: "another-user" }));
    const forbidden = await handleVendorPayoutPreparationPost(request(), database);
    expect(forbidden.status).toBe(403);
    expect(mocks.rpc).not.toHaveBeenCalled();

    mocks.from.mockReturnValue(billQuery({ ...bill, settlement_status: "awaiting_payment" }));
    const notFunded = await handleVendorPayoutPreparationPost(request(), database);
    expect(notFunded.status).toBe(409);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("calls only the preparation RPC and returns a non-submitted preparation", async () => {
    const response = await handleVendorPayoutPreparationPost(request(), database);
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(mocks.rpc).toHaveBeenCalledTimes(1);
    const [rpcName, args] = mocks.rpc.mock.calls[0] as [string, Record<string, unknown>];
    expect(rpcName).toBe("prepare_ngn_vendor_split_payout");
    expect(args).toMatchObject({
      _bill_id: billId,
      _idempotency_key: "vendor-payout-request-0001",
      _prepared_by: "creator-1",
    });
    expect(args["_payout_reference"]).toMatch(/^F3SV-[0-9a-f-]{36}$/i);

    const payload = await response.json();
    expect(payload.preparation).toMatchObject({
      id: preparationId,
      status: "prepared",
      amount: 2500,
      currency: "NGN",
      submissionStatus: "not_submitted",
      duplicate: false,
    });
    expect(JSON.stringify(payload)).not.toMatch(/accountNumber|ciphertext|flutterwave/i);
  });

  it("returns the existing preparation on an idempotent retry", async () => {
    mocks.rpc.mockResolvedValue({
      data: {
        status: "already_prepared",
        preparation_id: preparationId,
        payout_reference: "F3SV-45000000-0000-4000-8000-000000000010",
        duplicate: true,
      },
      error: null,
    });
    const response = await handleVendorPayoutPreparationPost(request(), database);
    expect(response.status).toBe(200);
    expect((await response.json()).preparation).toMatchObject({
      id: preparationId,
      duplicate: true,
      submissionStatus: "not_submitted",
    });
  });

  it("handles concurrent API retries without changing the preparation identity", async () => {
    // The RPC mock represents the database authority; no application-level lock is introduced.
    const sharedResult = {
      status: "prepared",
      preparation_id: preparationId,
      payout_reference: "F3SV-45000000-0000-4000-8000-000000000010",
      duplicate: true,
    };
    const queryBuilders: ReturnType<typeof billQuery>[] = [];
    mocks.from.mockImplementation(() => {
      const query = billQuery(bill);
      queryBuilders.push(query);
      return query;
    });
    mocks.rpc.mockImplementation(async () => ({ data: sharedResult, error: null }));

    const responses = await Promise.all(
      Array.from({ length: 12 }, () =>
        handleVendorPayoutPreparationPost(
          request({ billId }, "vendor-payout-concurrent-key-01"),
          database,
        ),
      ),
    );

    expect(responses.every((response) => response.status === 200)).toBe(true);
    const payloads = await Promise.all(responses.map((response) => response.json()));
    expect(new Set(payloads.map((payload) => payload.preparation.id))).toEqual(new Set([preparationId]));
    expect(new Set(payloads.map((payload) => payload.preparation.payoutReference))).toEqual(
      new Set([sharedResult.payout_reference]),
    );
    expect(mocks.from).toHaveBeenCalledTimes(12);
    expect(queryBuilders).toHaveLength(12);
    expect(new Set(queryBuilders).size).toBe(12);
    expect(mocks.rpc).toHaveBeenCalledTimes(12);
    expect(mocks.rpc.mock.calls.every((call) => call[0] === "prepare_ngn_vendor_split_payout")).toBe(true);
  });

  it("fails closed when the database cannot confirm preparation", async () => {
    mocks.rpc.mockResolvedValue({ data: null, error: { message: "internal database detail" } });
    const response = await handleVendorPayoutPreparationPost(request(), database);
    expect(response.status).toBe(409);
    expect(JSON.stringify(await response.json())).not.toContain("internal database detail");
  });
});
