import {
  breetStablecoinWithdrawalRequestSchema,
  breetWithdrawalLookupResponseSchema,
  breetWithdrawalSubmitResponseSchema,
  type BreetWithdrawalLookup,
  type BreetStablecoinToken,
} from "./breet-withdrawal-contract";

type BreetEnvironment = "sandbox" | "production";

function providerConfig() {
  const appId = process.env["BREET_APP_ID"];
  const appSecret = process.env["BREET_APP_SECRET"];
  const pin = process.env["BREET_WITHDRAWAL_PIN"];
  const environment: BreetEnvironment = process.env["BREET_ENV"] === "production" ? "production" : "sandbox";

  if (!appId || !appSecret || !pin) {
    throw new Error("Breet withdrawal credentials are not configured on the server.");
  }
  // This implementation is deliberately sandbox-only. Production is rejected
  // even if someone accidentally sets the general BREET_ENV variable.
  if (environment !== "sandbox") {
    throw new Error("Breet stablecoin withdrawals are restricted to sandbox.");
  }
  if (process.env["BREET_STABLECOIN_WITHDRAWALS_ENABLED"] !== "true") {
    throw new Error("Breet stablecoin withdrawals are disabled.");
  }
  return { appId, appSecret, pin, environment };
}

async function request(path: string, init?: RequestInit): Promise<unknown> {
  const config = providerConfig();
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
  const config = providerConfig();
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
  });
  const parsed = breetWithdrawalSubmitResponseSchema.safeParse(raw);
  if (!parsed.success) {
    throw new Error("Breet returned an unrecognised withdrawal submission response.");
  }
  return parsed.data.data.id;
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
