import { timingSafeEqual } from "node:crypto";
import { isIP } from "node:net";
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

  // Stored, duplicate, stale and terminal-ignored deliveries all receive 2xx.
  // This endpoint records evidence only: it never credits a wallet.
  return Response.json({ received: true, result: data ?? { status: "stored" }, automaticCreditEnabled: false }, {
    status: 200,
    headers: { "Cache-Control": "no-store" },
  });
}
