import { afterEach, describe, expect, it, vi } from "vitest";
import {
  fetchBreetStablecoinWithdrawal,
  fetchBreetStablecoinWithdrawalPricing,
  isBreetReadOnlyProviderConfigured,
  submitBreetStablecoinWithdrawal,
} from "./breet-withdrawal-provider.server";

const providerWithdrawal = {
  success: true,
  data: {
    id: "697251ed397a53d0cb7b228b",
    amount: 10,
    originalAmount: 10,
    currency: "usd",
    status: "pending",
    reference: "697251ed397a53d0cb7b228b",
    externalId: "F3C-12345678-1234-1234-1234-123456789012",
    fee: 0,
    meta: {
      walletAddress: "0x1234567890123456789012345678901234567890",
      network: "SOL",
      token: "USDT",
      type: "address",
    },
  },
};

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe("Breet provider environment separation", () => {
  it("allows a production-authenticated GET lookup without requiring the withdrawal PIN or submit flag", async () => {
    vi.stubEnv("BREET_APP_ID", "test-app-id");
    vi.stubEnv("BREET_APP_SECRET", "test-app-secret");
    vi.stubEnv("BREET_ENV", "production");
    vi.stubEnv("BREET_WITHDRAWAL_PIN", "");
    vi.stubEnv("BREET_STABLECOIN_WITHDRAWALS_ENABLED", "false");

    const fetchMock = vi.fn().mockResolvedValue(new Response(JSON.stringify(providerWithdrawal), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    }));
    vi.stubGlobal("fetch", fetchMock);

    expect(isBreetReadOnlyProviderConfigured()).toBe(true);
    const result = await fetchBreetStablecoinWithdrawal(providerWithdrawal.data.id);

    expect(result.status).toBe("pending");
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [url, init] = fetchMock.mock.calls[0] as [string, RequestInit];
    expect(url).toBe("https://api.breet.io/v1/payments/withdrawal/697251ed397a53d0cb7b228b");
    expect(init.headers).toMatchObject({
      "x-app-id": "test-app-id",
      "x-app-secret": "test-app-secret",
      "X-Breet-Env": "production",
    });
  });

  it("fetches current enabled stablecoin network fees and the configured fee bearer with read-only production GETs", async () => {
    vi.stubEnv("BREET_APP_ID", "test-app-id");
    vi.stubEnv("BREET_APP_SECRET", "test-app-secret");
    vi.stubEnv("BREET_ENV", "production");

    const responses = [
      {
        success: true,
        data: {
          tokens: [
            { symbol: "USDT", enabled: true, networks: [
              { network: "TRC20", enabled: true, fee: 1 },
              { network: "ERC20", enabled: false, fee: 5 },
            ] },
            { symbol: "USDC", enabled: true, networks: [
              { network: "BASE", enabled: true, fee: 0.1 },
            ] },
            { symbol: "BTC", enabled: true, networks: [] },
          ],
        },
      },
      { success: true, data: { withdrawalFeeBearer: "user" } },
    ];
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify(responses[0]), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify(responses[1]), { status: 200 }));
    vi.stubGlobal("fetch", fetchMock);

    const result = await fetchBreetStablecoinWithdrawalPricing();
    expect(result).toEqual({
      feeBearer: "user",
      tokens: [
        { token: "USDT", networks: [{ network: "TRC20", providerFee: "1" }] },
        { token: "USDC", networks: [{ network: "BASE", providerFee: "0.1" }] },
      ],
    });
    expect(fetchMock).toHaveBeenCalledTimes(2);
    for (const call of fetchMock.mock.calls) {
      const init = call[1] as RequestInit;
      expect(init.method ?? "GET").toBe("GET");
      expect(init.headers).toMatchObject({ "X-Breet-Env": "production" });
    }
  });

  it("fails closed when Breet omits the fee-bearer setting", async () => {
    vi.stubEnv("BREET_APP_ID", "test-app-id");
    vi.stubEnv("BREET_APP_SECRET", "test-app-secret");
    vi.stubEnv("BREET_ENV", "production");

    const responses = [
      { success: true, data: { tokens: [] } },
      { success: true, data: {} },
    ];
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify(responses[0]), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify(responses[1]), { status: 200 }));
    vi.stubGlobal("fetch", fetchMock);

    await expect(fetchBreetStablecoinWithdrawalPricing()).rejects.toThrow(
      "Breet did not return a complete, verifiable withdrawal pricing configuration.",
    );
  });

  it("keeps production withdrawal submission disabled even when production API credentials are present", async () => {
    vi.stubEnv("BREET_APP_ID", "test-app-id");
    vi.stubEnv("BREET_APP_SECRET", "test-app-secret");
    vi.stubEnv("BREET_ENV", "production");
    vi.stubEnv("BREET_WITHDRAWAL_PIN", "1234");
    vi.stubEnv("BREET_STABLECOIN_WITHDRAWALS_ENABLED", "true");

    const fetchMock = vi.fn();
    vi.stubGlobal("fetch", fetchMock);

    await expect(submitBreetStablecoinWithdrawal({
      amountUsd: 10,
      walletAddress: "0x1234567890123456789012345678901234567890",
      token: "USDT",
      network: "SOL",
      externalId: "F3C-12345678-1234-1234-1234-123456789012",
    })).rejects.toThrow("Breet stablecoin withdrawal submission is disabled outside the approved sandbox gate.");
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("does not treat missing credentials or an unknown environment as a configured read-only provider", () => {
    vi.stubEnv("BREET_APP_ID", "test-app-id");
    vi.stubEnv("BREET_APP_SECRET", "");
    vi.stubEnv("BREET_ENV", "production");
    expect(isBreetReadOnlyProviderConfigured()).toBe(false);

    vi.stubEnv("BREET_APP_SECRET", "test-app-secret");
    vi.stubEnv("BREET_ENV", "live-ish");
    expect(isBreetReadOnlyProviderConfigured()).toBe(false);
  });
});
