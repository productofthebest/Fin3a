// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  verifyBearer: vi.fn(),
  from: vi.fn(),
  rpc: vi.fn(),
  listNigerianBanks: vi.fn(),
  resolveBankAccount: vi.fn(),
}));

vi.mock("@/lib/api-auth.server", () => ({
  verifyBearer: mocks.verifyBearer,
  jsonError: (status: number, error: string) => Response.json({ error }, { status }),
}));
vi.mock("@/lib/flutterwave.server", () => ({
  listNigerianBanks: mocks.listNigerianBanks,
  resolveBankAccount: mocks.resolveBankAccount,
}));
vi.mock("@/integrations/supabase/client.server", () => ({
  supabaseAdmin: { from: mocks.from, rpc: mocks.rpc },
}));

import { handleVendorBeneficiaryPost } from "./vendor-beneficiary";

const billId = "35000000-0000-4000-8000-000000000010";
const accountNumber = "0123456789";
const bill = {
  id: billId,
  creator_id: "creator-1",
  currency: "NGN",
  status: "open",
  settlement_mode: "ngn_vendor",
  settlement_status: "awaiting_payment",
};

function request(body: unknown) {
  return new Request("http://localhost/api/split-bill/vendor-beneficiary", {
    method: "POST",
    headers: { authorization: "Bearer test.jwt.token", "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function queryResult(data: unknown, error: unknown = null) {
  const query = {
    select: vi.fn(() => query),
    eq: vi.fn(() => query),
    maybeSingle: vi.fn(async () => ({ data, error })),
  };
  return query;
}

describe("POST /api/split-bill/vendor-beneficiary", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    process.env["FIN3A_VENDOR_BANK_ENCRYPTION_KEY_VERSION"] = "v1";
    process.env["FIN3A_VENDOR_BANK_ENCRYPTION_KEY_V1"] = Buffer.alloc(32, 9).toString("base64");
    mocks.verifyBearer.mockResolvedValue({ userId: "creator-1", supabase: {} });
    mocks.from.mockImplementation((table: string) =>
      table === "split_bills" ? queryResult(bill) : queryResult(null),
    );
    mocks.rpc.mockResolvedValue({ data: { status: "registered" }, error: null });
    mocks.listNigerianBanks.mockResolvedValue([{ code: "044", name: "Access Bank" }]);
    mocks.resolveBankAccount.mockResolvedValue({
      accountName: "Verified Vendor Ltd",
      accountNumber,
    });
  });

  it("rejects unauthenticated requests before touching the database", async () => {
    mocks.verifyBearer.mockResolvedValue({
      error: Response.json({ error: "unauthorized" }, { status: 401 }),
    });
    const response = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber }),
    );
    expect(response.status).toBe(401);
    expect(mocks.from).not.toHaveBeenCalled();
  });

  it("validates input before provider or database calls", async () => {
    const response = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber: "123" }),
    );
    expect(response.status).toBe(400);
    expect(mocks.from).not.toHaveBeenCalled();
    expect(mocks.listNigerianBanks).not.toHaveBeenCalled();
  });

  it("allows only the bill creator", async () => {
    mocks.from.mockImplementation((table: string) =>
      table === "split_bills"
        ? queryResult({ ...bill, creator_id: "someone-else" })
        : queryResult(null),
    );
    const response = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber }),
    );
    expect(response.status).toBe(403);
    expect(mocks.listNigerianBanks).not.toHaveBeenCalled();
  });

  it("rejects an existing beneficiary and an ineligible bill", async () => {
    mocks.from.mockImplementation((table: string) =>
      table === "split_bills" ? queryResult(bill) : queryResult({ id: "already-registered" }),
    );
    const duplicate = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber }),
    );
    expect(duplicate.status).toBe(409);
    expect(mocks.listNigerianBanks).not.toHaveBeenCalled();

    mocks.from.mockImplementation((table: string) =>
      table === "split_bills"
        ? queryResult({ ...bill, settlement_status: "funding" })
        : queryResult(null),
    );
    const locked = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber }),
    );
    expect(locked.status).toBe(409);
  });

  it("verifies the Nigerian bank account and atomically stores encrypted details", async () => {
    const response = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber }),
    );
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const payload = await response.json();
    expect(payload.beneficiary).toMatchObject({
      bankName: "Access Bank",
      accountName: "Verified Vendor Ltd",
      accountNumberLast4: "6789",
      verificationStatus: "verified",
    });
    expect(JSON.stringify(payload)).not.toContain(accountNumber);
    expect(mocks.resolveBankAccount).toHaveBeenCalledWith(accountNumber, "044");
    expect(mocks.rpc).toHaveBeenCalledTimes(1);
    const [rpcName, args] = mocks.rpc.mock.calls[0] as [string, Record<string, unknown>];
    expect(rpcName).toBe("register_ngn_vendor_split_beneficiary");
    expect(args).toMatchObject({
      _bill_id: billId,
      _created_by: "creator-1",
      _bank_code: "044",
      _bank_name: "Access Bank",
      _account_name: "Verified Vendor Ltd",
      _account_number_last4: "6789",
      _key_version: "v1",
    });
    expect(args["_ciphertext"]).toMatch(/^\\x[0-9a-f]{76}$/);
    expect(args["_ciphertext"]).not.toContain(accountNumber);
  });

  it("fails closed when bank verification or atomic persistence fails", async () => {
    mocks.resolveBankAccount.mockResolvedValue({
      accountName: "Wrong account",
      accountNumber: "9999999999",
    });
    const mismatch = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber }),
    );
    expect(mismatch.status).toBe(422);
    expect(mocks.rpc).not.toHaveBeenCalled();

    mocks.resolveBankAccount.mockResolvedValue({
      accountName: "Verified Vendor Ltd",
      accountNumber,
    });
    mocks.rpc.mockResolvedValue({ data: null, error: { message: "database failure" } });
    const persistence = await handleVendorBeneficiaryPost(
      request({ billId, bankCode: "044", accountNumber }),
    );
    expect(persistence.status).toBe(503);
    expect(JSON.stringify(await persistence.json())).not.toContain(accountNumber);
  });
});
