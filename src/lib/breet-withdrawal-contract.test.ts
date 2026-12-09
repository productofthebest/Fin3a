import { describe, expect, it } from "vitest";
import {
  breetStablecoinWithdrawalRequestSchema,
  breetWithdrawalLookupResponseSchema,
  breetWithdrawalSubmitResponseSchema,
  breetWithdrawalWebhookSchema,
} from "./breet-withdrawal-contract";

describe("Breet stablecoin withdrawal contracts", () => {
  it("accepts the documented USDT Solana withdrawal request", () => {
    expect(breetStablecoinWithdrawalRequestSchema.safeParse({
      amount: 10,
      pin: "1234",
      walletAddress: "14grJpemFaf88c8tiVb77W7TYg2W3ir6pfkKz3YjhhZ5",
      token: "USDT",
      network: "SOL",
      externalId: "F3C-12345678-1234-1234-1234-123456789012",
    }).success).toBe(true);
  });

  it("rejects a network not documented for the selected token", () => {
    expect(breetStablecoinWithdrawalRequestSchema.safeParse({
      amount: 10,
      pin: "1234",
      walletAddress: "0x1234567890123456789012345678901234567890",
      token: "USDT",
      network: "BASE",
      externalId: "F3C-12345678-1234-1234-1234-123456789012",
    }).success).toBe(false);
  });

  it("accepts the documented submit response with only a provider id", () => {
    expect(breetWithdrawalSubmitResponseSchema.safeParse({
      success: true,
      message: "withdrawal initiated successfully",
      data: { id: "697251ed397a53d0cb7b228b" },
    }).success).toBe(true);
  });

  it("accepts a documented independently fetched pending withdrawal", () => {
    expect(breetWithdrawalLookupResponseSchema.safeParse({
      success: true,
      message: "data fetched",
      data: {
        id: "697251ed397a53d0cb7b228b",
        amount: 25,
        originalAmount: 25,
        currency: "usd",
        status: "pending",
        reference: "697251ed397a53d0cb7b228b",
        externalId: "F3C-12345678-1234-1234-1234-123456789012",
        fee: 0.1,
        meta: {
          walletAddress: "14grJpemFaf88c8tiVb77W7TYg2W3ir6pfkKz3YjhhZ5",
          network: "SOL",
          token: "USDT",
          assetId: "SOL_USDT_EWAY",
          type: "address",
        },
      },
    }).success).toBe(true);
  });

  it("accepts the documented webhook lifecycle and identity fields", () => {
    expect(breetWithdrawalWebhookSchema.safeParse({
      id: "697251ed397a53d0cb7b228b",
      event: "withdrawal.completed",
      eventId: "2d7f0b54-9c31-4e6a-8f27-b3e5a0c41d89",
      eventTime: "2026-01-15T13:35:15.967Z",
      amount: 25,
      originalAmount: 25,
      payoutAmount: 24.9,
      currency: "usd",
      status: "completed",
      reference: "697251ed397a53d0cb7b228b",
      externalId: "F3C-12345678-1234-1234-1234-123456789012",
      fee: 0.1,
      txHash: "0x123abcdef",
      meta: {
        walletAddress: "14grJpemFaf88c8tiVb77W7TYg2W3ir6pfkKz3YjhhZ5",
        network: "SOL",
        token: "USDT",
        type: "address",
      },
    }).success).toBe(true);
  });

  it("rejects an unrecognised terminal status rather than guessing", () => {
    const result = breetWithdrawalWebhookSchema.safeParse({
      id: "withdrawal-1",
      event: "withdrawal.completed",
      eventId: "event-1",
      eventTime: "2026-01-15T13:35:15.967Z",
      amount: 25,
      originalAmount: 25,
      currency: "usd",
      status: "successful",
      reference: "withdrawal-1",
      externalId: "F3C-12345678-1234-1234-1234-123456789012",
      fee: 0,
      meta: { walletAddress: "address", network: "SOL", token: "USDT", type: "address" },
    });
    expect(result.success).toBe(false);
  });
});
