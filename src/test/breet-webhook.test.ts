import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  breetEventKind,
  breetWebhookPayloadSchema,
  isAllowedBreetSourceIp,
  isBreetTerminalEvent,
} from "../lib/breet-webhook";

const { rpcMock } = vi.hoisted(() => ({ rpcMock: vi.fn() }));

vi.mock("@/integrations/supabase/client.server", () => ({
  supabaseAdmin: { rpc: rpcMock },
}));

import { handleBreetWebhook } from "../lib/breet-webhook.server";

const TRADE_ID = "692f91aa729255932afe9078";
const DESTINATION = "6DKYpZfd86BUDTjPe4E3JEGwnYW99KU3NDazk7BjpN8V";
const TX_HASH = "aa801188ukdjfhdbf3771dfdf86388b8b694a2ac0226748346y34kbc3";
const PROVIDER_ASSET_ID = "67063f653b4a1f6c7a60ec57";

function completedWebhook(overrides: Record<string, unknown> = {}) {
  return {
    event: "trade.completed",
    eventId: "evt_completed_001",
    eventTime: "2026-12-08T09:00:00.000Z",
    id: TRADE_ID,
    asset: "SOL_TEST",
    currency: "NGN",
    amountCredited: 20.88,
    destinationAddress: DESTINATION,
    txHash: TX_HASH,
    ...overrides,
  };
}

function providerTrade(overrides: Record<string, unknown> = {}) {
  return {
    id: TRADE_ID,
    amount: 20310.45645038847,
    amountReceived: 21.379427842514175,
    asset: PROVIDER_ASSET_ID,
    address: DESTINATION,
    txHash: TX_HASH,
    passAMLCheck: true,
    walletCredited: true,
    status: "completed",
    currency: "ngn",
    ...overrides,
  };
}

function webhookRequest(payload: Record<string, unknown>) {
  return new Request("https://fin3a.test/api/public/breet-webhook", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "x-webhook-secret": "test-webhook-secret",
      "x-breet-source-ip": "46.101.201.155",
    },
    body: JSON.stringify(payload),
  });
}

function fetchMock() {
  return vi.mocked(globalThis.fetch);
}

async function responseJson(response: Response) {
  return response.json() as Promise<Record<string, unknown>>;
}

describe("Breet webhook envelope", () => {
  it("accepts the documented flat event envelope", () => {
    const parsed = breetWebhookPayloadSchema.safeParse({
      event: "trade.completed",
      eventId: "evt_123",
      eventTime: "2026-12-07T09:00:00.000Z",
      id: TRADE_ID,
      asset: "USDT",
      currency: "NGN",
      amountCredited: 12500,
      destinationAddress: DESTINATION,
      txHash: TX_HASH,
    });
    expect(parsed.success).toBe(true);
  });

  it("rejects missing event identity and invalid event time", () => {
    expect(
      breetWebhookPayloadSchema.safeParse({
        event: "trade.pending",
        eventTime: "not-a-date",
      }).success,
    ).toBe(false);
  });

  it("accepts only Breet's exact published IPv4 addresses", () => {
    expect(isAllowedBreetSourceIp("46.101.201.155")).toBe(true);
    expect(isAllowedBreetSourceIp("46.101.201.155, 10.0.0.1")).toBe(false);
    expect(isAllowedBreetSourceIp("127.0.0.1")).toBe(false);
    expect(isAllowedBreetSourceIp(null)).toBe(false);
  });

  it("classifies only documented transaction events", () => {
    expect(breetEventKind("trade.completed")).toBe("trade");
    expect(breetEventKind("trade.flagged")).toBe("trade");
    expect(breetEventKind("withdrawal.processing")).toBe("withdrawal");
    expect(breetEventKind("trade.address.created")).toBe(null);
    expect(breetEventKind("trade.future_event")).toBe(null);
    expect(breetEventKind("withdrawal.future_event")).toBe(null);
    expect(breetEventKind("other.event")).toBe(null);
  });

  it("recognises terminal states that must never regress", () => {
    for (const event of [
      "trade.completed",
      "trade.deleted",
      "trade.settlement.failed",
      "withdrawal.completed",
      "withdrawal.reversed",
      "withdrawal.rejected",
    ]) {
      expect(isBreetTerminalEvent(event)).toBe(true);
    }
    expect(isBreetTerminalEvent("trade.pending")).toBe(false);
    expect(isBreetTerminalEvent("withdrawal.processing")).toBe(false);
  });
});

describe("Breet evidence-only deposit lifecycle", () => {
  beforeEach(() => {
    vi.stubEnv("BREET_WEBHOOK_SECRET", "test-webhook-secret");
    vi.stubEnv("BREET_APP_ID", "sandbox-app-id");
    vi.stubEnv("BREET_APP_SECRET", "sandbox-app-secret");
    vi.stubEnv("BREET_ENV", "sandbox");
    vi.stubEnv("BREET_WEBHOOK_IP_HEADER_CONFIGURED", "true");
    vi.stubGlobal("fetch", vi.fn());
    rpcMock.mockReset();
    rpcMock.mockImplementation(async (functionName: string) => {
      if (functionName === "record_breet_webhook_event") {
        return { data: { status: "stored", outcome: "applied" }, error: null };
      }
      return { data: { status: "recorded" }, error: null };
    });
  });

  afterEach(() => {
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("verifies a completed trade using Breet's documented lookup response without crediting Fin3a", async () => {
    fetchMock().mockResolvedValueOnce(
      Response.json({ success: true, data: providerTrade() }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(response.status).toBe(200);
    expect(body.verification).toBe("provider_verified");
    expect(body.automaticCreditEnabled).toBe(false);
    expect(fetchMock()).toHaveBeenCalledWith(
      "https://api.breet.io/v1/trades/transactions/" + TRADE_ID,
      expect.objectContaining({
        method: "GET",
        headers: expect.objectContaining({
          "x-app-id": "sandbox-app-id",
          "x-app-secret": "sandbox-app-secret",
          "X-Breet-Env": "sandbox",
        }),
      }),
    );
    expect(rpcMock).toHaveBeenNthCalledWith(
      2,
      "record_breet_transaction_verification",
      expect.objectContaining({
        _result: "provider_verified",
        _amount_credited: null,
        _amount_received: 21.379427842514175,
        _destination_address: DESTINATION,
        _asset: PROVIDER_ASSET_ID,
      }),
    );
    expect(rpcMock.mock.calls.map(([name]) => name)).toEqual([
      "record_breet_webhook_event",
      "record_breet_transaction_verification",
    ]);
  });

  it("stores a pending trade event without fetching or verifying a completed transaction", async () => {
    const response = await handleBreetWebhook(
      webhookRequest({
        event: "trade.pending",
        eventId: "evt_pending_001",
        eventTime: "2026-12-08T08:59:00.000Z",
        id: TRADE_ID,
      }),
    );
    const body = await responseJson(response);

    expect(response.status).toBe(200);
    expect(body.verification).toBe(null);
    expect(body.automaticCreditEnabled).toBe(false);
    expect(fetchMock()).not.toHaveBeenCalled();
    expect(rpcMock).toHaveBeenCalledTimes(1);
    expect(rpcMock).toHaveBeenCalledWith(
      "record_breet_webhook_event",
      expect.objectContaining({ _event_type: "trade.pending" }),
    );
  });

  it("rejects a lookup response that omits required documented verification fields", async () => {
    fetchMock().mockResolvedValueOnce(
      Response.json({
        success: true,
        data: {
          id: TRADE_ID,
          status: "completed",
          walletCredited: true,
        },
      }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.verification).toBe("invalid_response");
    expect(rpcMock).toHaveBeenNthCalledWith(
      2,
      "record_breet_transaction_verification",
      expect.objectContaining({ _result: "invalid_response" }),
    );
  });

  it("rejects a provider transaction ID that differs from the requested ID", async () => {
    fetchMock().mockResolvedValueOnce(
      Response.json({
        success: true,
        data: providerTrade({ id: "different_provider_trade_id" }),
      }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.verification).toBe("invalid_response");
    expect(rpcMock).toHaveBeenNthCalledWith(
      2,
      "record_breet_transaction_verification",
      expect.objectContaining({ _result: "invalid_response" }),
    );
  });

  it("rejects a destination address that differs from the webhook identity", async () => {
    fetchMock().mockResolvedValueOnce(
      Response.json({
        success: true,
        data: providerTrade({ address: "different_destination_address" }),
      }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.verification).toBe("invalid_response");
  });

  it("rejects a transaction hash that differs from the webhook identity", async () => {
    fetchMock().mockResolvedValueOnce(
      Response.json({
        success: true,
        data: providerTrade({ txHash: "different_transaction_hash" }),
      }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.verification).toBe("invalid_response");
  });

  it("rejects a currency that differs from the webhook identity", async () => {
    fetchMock().mockResolvedValueOnce(
      Response.json({
        success: true,
        data: providerTrade({ currency: "usd" }),
      }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.verification).toBe("invalid_response");
  });

  it.each([
    ["pending status", { status: "pending" }],
    ["failed AML screening", { passAMLCheck: false }],
    ["provider wallet not credited", { walletCredited: false }],
  ])("rejects a provider trade with %s", async (_label, overrides) => {
    fetchMock().mockResolvedValueOnce(
      Response.json({ success: true, data: providerTrade(overrides) }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.verification).toBe("provider_rejected");
    expect(body.automaticCreditEnabled).toBe(false);
  });

  it("records provider unavailability when Breet returns a non-success HTTP response", async () => {
    fetchMock().mockResolvedValueOnce(new Response("unavailable", { status: 503 }));

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.verification).toBe("unavailable");
    expect(body.automaticCreditEnabled).toBe(false);
  });

  it("does not refetch or reverify a duplicate webhook event", async () => {
    rpcMock.mockResolvedValueOnce({
      data: { status: "duplicate" },
      error: null,
    });

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);

    expect(body.result).toEqual({ status: "duplicate" });
    expect(body.verification).toBe(null);
    expect(fetchMock()).not.toHaveBeenCalled();
    expect(rpcMock).toHaveBeenCalledTimes(1);
  });

  it("does not refetch or reverify an out-of-order event ignored after terminal completion", async () => {
    rpcMock.mockResolvedValueOnce({
      data: { status: "stored", outcome: "terminal_ignored" },
      error: null,
    });

    const response = await handleBreetWebhook(
      webhookRequest({
        event: "trade.pending",
        eventId: "evt_late_pending_001",
        eventTime: "2026-12-08T09:01:00.000Z",
        id: TRADE_ID,
      }),
    );
    const body = await responseJson(response);

    expect(body.result).toEqual({
      status: "stored",
      outcome: "terminal_ignored",
    });
    expect(body.verification).toBe(null);
    expect(fetchMock()).not.toHaveBeenCalled();
    expect(rpcMock).toHaveBeenCalledTimes(1);
  });

  it("does not refetch or reverify a stale event", async () => {
    rpcMock.mockResolvedValueOnce({
      data: { status: "stored", outcome: "stale" },
      error: null,
    });

    const response = await handleBreetWebhook(
      webhookRequest({
        event: "trade.pending",
        eventId: "evt_stale_pending_001",
        eventTime: "2026-12-08T08:00:00.000Z",
        id: TRADE_ID,
      }),
    );

    expect(response.status).toBe(200);
    expect(fetchMock()).not.toHaveBeenCalled();
    expect(rpcMock).toHaveBeenCalledTimes(1);
  });

  it("never invokes a ledger or wallet-balance mutation RPC", async () => {
    fetchMock().mockResolvedValueOnce(
      Response.json({ success: true, data: providerTrade() }),
    );

    const response = await handleBreetWebhook(webhookRequest(completedWebhook()));
    const body = await responseJson(response);
    const rpcNames = rpcMock.mock.calls.map(([name]) => name);

    expect(body.automaticCreditEnabled).toBe(false);
    expect(rpcNames).not.toContain("create_account_ledger_entry");
    expect(rpcNames).not.toContain("credit_wallet");
    expect(rpcNames).not.toContain("update_wallet_balance");
    expect(rpcNames).toEqual([
      "record_breet_webhook_event",
      "record_breet_transaction_verification",
    ]);
  });
});
