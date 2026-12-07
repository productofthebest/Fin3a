import { describe, expect, it } from "vitest";
import {
  breetEventKind,
  breetWebhookPayloadSchema,
  isAllowedBreetSourceIp,
  isBreetTerminalEvent,
} from "../lib/breet-webhook";

describe("Breet webhook envelope", () => {
  it("accepts the documented flat event envelope", () => {
    const parsed = breetWebhookPayloadSchema.safeParse({
      event: "trade.completed",
      eventId: "evt_123",
      eventTime: "2026-12-07T09:00:00.000Z",
      id: "trade_123",
      asset: "USDT",
      currency: "NGN",
      amountCredited: "12500.00",
      destinationAddress: "TExampleAddress123456789",
      txHash: "0xabc",
    });
    expect(parsed.success).toBe(true);
  });

  it("rejects missing event identity and invalid event time", () => {
    expect(breetWebhookPayloadSchema.safeParse({ event: "trade.pending", eventTime: "not-a-date" }).success).toBe(false);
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
    for (const event of ["trade.completed", "trade.deleted", "trade.settlement.failed", "withdrawal.completed", "withdrawal.reversed", "withdrawal.rejected"]) {
      expect(isBreetTerminalEvent(event)).toBe(true);
    }
    expect(isBreetTerminalEvent("trade.pending")).toBe(false);
    expect(isBreetTerminalEvent("withdrawal.processing")).toBe(false);
  });
});
