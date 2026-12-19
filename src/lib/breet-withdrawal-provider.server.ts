import { z } from "zod";
import {
  breetStablecoinWithdrawalRequestSchema,
  breetWithdrawalLookupResponseSchema,
  breetWithdrawalSubmitResponseSchema,
  type BreetWithdrawalLookup,
  type BreetStablecoinToken,
} from "./breet-withdrawal-contract";

type BreetRequestMode = "read" | "sandbox_submit";

function providerConfig(mode: BreetRequestMode = "read") {
  const appId = process.env["BREET_APP_ID"];
  const appSecret = process.env["BREET_APP_SECRET"];
  const environment = process.env["BREET_ENV"];

  if (!appId || !appSecret) {
    throw new Error("Breet API credentials are not configured on the server.");
  }
  if (environment !== "sandbox" && environment !== "production") {
    throw new Error("Breet API environment must be sandbox or production.");
  }

  // Production credentials may be used for authenticated GET reconciliation.
  // Provider submissions remain explicitly sandbox-only until treasury and
  // financial finalization controls are separately reviewed and activated.
  if (mode === "sandbox_submit") {
    const pin = process.env["BREET_WITHDRAWAL_PIN"];
    if (environment !== "sandbox" || !pin
      || process.env["BREET_STABLECOIN_WITHDRAWALS_ENABLED"] !== "true") {
      throw new Error("Breet stablecoin withdrawal submission is disabled outside the approved sandbox gate.");
    }
    return { appId, appSecret, environment, pin };
  }

  return { appId, appSecret, environment };
}

export function isBreetReadOnlyProviderConfigured(): boolean {
  return Boolean(
    process.env["BREET_APP_ID"]
    && process.env["BREET_APP_SECRET"]
    && (process.env["BREET_ENV"] === "sandbox" || process.env["BREET_ENV"] === "production"),
  );
}

async function request(path: string, init?: RequestInit, mode: BreetRequestMode = "read"): Promise<unknown> {
  const config = providerConfig(mode);
  const response = await fetch(`https://api.breet.io/v1${path}`, {
    ...init,
    cache: "no-store",
    redirect: "error",
    signal: AbortSignal.timeout(15_000),
    headers: {
      "x-app-id": config.appId,
      "x-app-secret": config.appSecret,
      "X-Breet-Env": config.environment,
      ...(init?.body ? { "Content-Type": "application/json" } : {}),
      ...(init?.headers ?? {}),
    },
  });
  const body: unknown = await response.json().catch(() => null);
  if (!response.ok) {
    // Do not log or expose provider response bodies; they can contain account data.
    throw new Error(`Breet request failed with HTTP ${response.status}.`);
  }
  return body;
}

export async function submitBreetStablecoinWithdrawal(input: {
  amountUsd: number;
  walletAddress: string;
  token: BreetStablecoinToken;
  network: string;
  externalId: string;
}) {
  const config = providerConfig("sandbox_submit");
  const payload = breetStablecoinWithdrawalRequestSchema.parse({
    amount: input.amountUsd,
    pin: config.pin,
    walletAddress: input.walletAddress,
    token: input.token,
    network: input.network,
    externalId: input.externalId,
  });
  const raw = await request("/payments/withdraw/address", {
    method: "POST",
    body: JSON.stringify(payload),
  }, "sandbox_submit");
  const parsed = breetWithdrawalSubmitResponseSchema.safeParse(raw);
  if (!parsed.success) {
    throw new Error("Breet returned an unrecognised withdrawal submission response.");
  }
  return parsed.data.data.id;
}

 
const breetSupportedWithdrawalAssetsResponseSchema = z.object({
  success: z.literal(true),
  data: z.object({
    tokens: z.array(z.object({
      symbol: z.string().min(1),
      enabled: z.boolean(),
      networks: z.array(z.object({
        network: z.string().min(1),
        enabled: z.boolean(),
        fee: z.number().nonnegative().finite().nullable().optional(),
      }).passthrough()),
    }).passthrough()),
  }).passthrough(),
}).passthrough();

const breetAccountWithdrawalSettingsResponseSchema = z.object({
  success: z.literal(true),
  data: z.object({
    withdrawalFeeBearer: z.enum(["user", "business"]),
  }).passthrough(),
}).passthrough();

export type BreetStablecoinWithdrawalPricing = {
  feeBearer: "user" | "business";
  tokens: Array<{
    token: "USDT" | "USDC";
    networks: Array<{ network: string; providerFee: string }>;
  }>;
};

/** Fetch current enabled stablecoin networks, their provider fees, and the
 * integration's actual fee-bearer policy. This is GET-only and never submits
 * or reserves a withdrawal. */
export async function fetchBreetStablecoinWithdrawalPricing(): Promise<BreetStablecoinWithdrawalPricing> {
  const [assetsRaw, accountRaw] = await Promise.all([
    request("/payments/supported-assets-info"),
    request("/users/fetch-integration"),
  ]);
  const assets = breetSupportedWithdrawalAssetsResponseSchema.safeParse(assetsRaw);
  const account = breetAccountWithdrawalSettingsResponseSchema.safeParse(accountRaw);
  if (!assets.success || !account.success) {
    throw new Error("Breet did not return a complete, verifiable withdrawal pricing configuration.");
  }

  const tokens = assets.data.data.tokens
    .filter((token): token is typeof token & { symbol: "USDT" | "USDC" } =>
      token.enabled && (token.symbol === "USDT" || token.symbol === "USDC"))
    .map(token => ({
      token: token.symbol,
      networks: token.networks
        .filter(network => network.enabled && network.fee !== undefined && network.fee !== null)
        .map(network => ({ network: network.network, providerFee: String(network.fee) })),
    }));

  return { feeBearer: account.data.data.withdrawalFeeBearer, tokens };
}

export async function fetchBreetStablecoinWithdrawal(idOrExternalId: string): Promise<BreetWithdrawalLookup> {
  if (!idOrExternalId || idOrExternalId.length > 120 || /[/?#]/.test(idOrExternalId)) {
    throw new Error("Invalid Breet withdrawal reference.");
  }
  const raw = await request(`/payments/withdrawal/${encodeURIComponent(idOrExternalId)}`);
  const parsed = breetWithdrawalLookupResponseSchema.safeParse(raw);
  if (!parsed.success) {
    throw new Error("Breet returned an unrecognised withdrawal verification response.");
  }
  return parsed.data.data;
}
