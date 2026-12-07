import { timingSafeEqual } from "node:crypto";
import { isIP } from "node:net";
import { z } from "zod";
import {
  breetWebhookPayloadSchema,
  isAllowedBreetSourceIp,
} from "./breet-webhook";

const MAX_BODY_BYTES = 64 * 1024;

function safeSecretMatch(received: string | null, expected: string | undefined): boolean {
  if (!received || !expected) return false;
  const a = Buffer.from(received, "utf8");
  const b = Buffer.from(expected, "utf8");
  return a.length === b.length && timingSafeEqual(a, b);
}

export function breetWebhookReadiness() {
  return {
    ready: Boolean(
      process.env["BREET_WEBHOOK_SECRET"] &&
      process.env["BREET_APP_ID"] &&
      process.env["BREET_APP_SECRET"] &&
      process.env["BREET_WEBHOOK_IP_HEADER_CONFIGURED"] === "true"
    ),
    sourceIpHeader: "x-breet-source-ip",
    automaticCreditEnabled: false,
  };
}


const providerAmountSchema = z.union([z.string(), z.number()])
  .transform((value) => Number(value))
  .pipe(z.number().finite().nonnegative())
  .nullable()
  .optional();

const providerTradeSchema = z.object({
  id: z.string().min(1).max(160),
  status: z.string().max(80),
  walletCredited: z.boolean(),
  passAMLCheck: z.boolean(),
  currency: z.string().max(12).nullable().optional(),
  amountCredited: providerAmountSchema,
  amountReceived: providerAmountSchema,
  address: z.string().max(200).nullable().optional(),
  asset: z.string().max(40).nullable().optional(),
});

async function verifyCompletedTrade(eventId: string, providerId: string): Promise<string> {
  const appId = process.env["BREET_APP_ID"];
  const appSecret = process.env["BREET_APP_SECRET"];
  const environment = process.env["BREET_ENV"] === "production" ? "production" : "sandbox";
  let result: "provider_verified" | "provider_rejected" | "unavailable" | "invalid_response" = "unavailable";
  let fields: Record<string, unknown> = {};

  try {
    if (!appId || !appSecret) throw new Error("Breet credentials unavailable");
    const response = await fetch(`https://api.breet.io/v1/trades/transactions/${encodeURIComponent(providerId)}`, {
      method: "GET",
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(12_000),
      headers: {
        "x-app-id": appId,
        "x-app-secret": appSecret,
        "X-Breet-Env": environment,
      },
    });
    if (!response.ok) throw new Error("Breet verification request failed");
    const body = await response.json().catch(() => null) as { success?: boolean; data?: unknown } | null;
    const parsed = body?.success === true ? providerTradeSchema.safeParse(body.data) : null;
    if (!parsed || !parsed.success) {
      result = "invalid_response";
    } else if (parsed.data.id !== providerId) {
      result = "invalid_response";
    } else {
      const trade = parsed.data;
      result = trade.status === "completed" && trade.walletCredited && trade.passAMLCheck
        ? "provider_verified"
        : "provider_rejected";
      fields = {
        _provider_status: trade.status,
        _wallet_credited: trade.walletCredited,
        _pass_aml_check: trade.passAMLCheck,
        _currency: trade.currency ?? null,
        _amount_credited: trade.amountCredited ?? null,
        _amount_received: trade.amountReceived ?? null,
        _destination_address: trade.address ?? null,
        _asset: trade.asset ?? null,
      };
    }
  } catch {
    result = "unavailable";
  }

  const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
  const { error } = await (supabaseAdmin as any).rpc("record_breet_transaction_verification", {
    _event_id: eventId,
    _provider_id: providerId,
    _result: result,
    _provider_status: fields["_provider_status"] ?? null,
    _wallet_credited: fields["_wallet_credited"] ?? null,
    _pass_aml_check: fields["_pass_aml_check"] ?? null,
    _currency: fields["_currency"] ?? null,
    _amount_credited: fields["_amount_credited"] ?? null,
    _amount_received: fields["_amount_received"] ?? null,
    _destination_address: fields["_destination_address"] ?? null,
    _asset: fields["_asset"] ?? null,
  });
  if (error) return "verification_evidence_write_failed";
  return result;
}

export async function handleBreetWebhook(request: Request): Promise<Response> {
  const readiness = breetWebhookReadiness();
  if (!readiness.ready) {
    return Response.json({ error: "Breet webhook is not configured." }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }

  if (!safeSecretMatch(request.headers.get("x-webhook-secret"), process.env["BREET_WEBHOOK_SECRET"])) {
    return Response.json({ error: "Unauthorized." }, { status: 401, headers: { "Cache-Control": "no-store" } });
  }

  // This header must be stripped from external requests and overwritten by the trusted
  // hosting ingress. Never fall back to arbitrary x-forwarded-for / x-real-ip values.
  const sourceIp = request.headers.get("x-breet-source-ip")?.trim() ?? "";
  if (isIP(sourceIp) !== 4 || !isAllowedBreetSourceIp(sourceIp)) {
    return Response.json({ error: "Untrusted webhook source." }, { status: 403, headers: { "Cache-Control": "no-store" } });
  }

  const contentLength = Number(request.headers.get("content-length") ?? 0);
  if (contentLength > MAX_BODY_BYTES) {
    return Response.json({ error: "Payload too large." }, { status: 413, headers: { "Cache-Control": "no-store" } });
  }

  let raw: string;
  try {
    if (!request.body) throw new Error("Missing body");
    const reader = request.body.getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_BODY_BYTES) {
        await reader.cancel();
        return Response.json({ error: "Payload too large." }, { status: 413, headers: { "Cache-Control": "no-store" } });
      }
      chunks.push(value);
    }
    const bytes = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.byteLength;
    }
    raw = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return Response.json({ error: "Invalid request body." }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }

  let json: unknown;
  try {
    json = JSON.parse(raw);
  } catch {
    return Response.json({ error: "Invalid JSON." }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }
  const parsed = breetWebhookPayloadSchema.safeParse(json);
  if (!parsed.success) {
    return Response.json({ error: "Invalid Breet event envelope." }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }

  const payload = parsed.data;
  const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
  const { data, error } = await (supabaseAdmin as any).rpc("record_breet_webhook_event", {
    _event_id: payload.eventId,
    _event_type: payload.event,
    _event_time: new Date(payload.eventTime).toISOString(),
    _provider_id: payload.id ?? null,
    _source_ip: sourceIp,
    _payload: json,
  });

  if (error) {
    // Non-2xx asks Breet to retry; no success is acknowledged until evidence is durable.
    return Response.json({ error: "Could not safely store webhook event." }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }

  // Independently fetch completed trade status from Breet. This only records
  // provider evidence; it does not match a Fin3a intent or credit a wallet.
  let verification: string | null = null;
  const stored = data as { status?: string; outcome?: string } | null;
  if (payload.event === "trade.completed" && payload.id && stored?.status === "stored" && stored.outcome === "applied") {
    verification = await verifyCompletedTrade(payload.eventId, payload.id);
  }

  // Stored, duplicate, stale and terminal-ignored deliveries all receive 2xx.
  // This endpoint records evidence only: it never credits a wallet.
  return Response.json({ received: true, result: data ?? { status: "stored" }, verification, automaticCreditEnabled: false }, {
    status: 200,
    headers: { "Cache-Control": "no-store" },
  });
}
