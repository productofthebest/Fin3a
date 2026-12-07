import { randomUUID } from "node:crypto";
import { createFileRoute } from "@tanstack/react-router";
import { jsonError, verifyBearer } from "@/lib/api-auth.server";

export type PayoutPreparationDatabase = Pick<
  typeof import("@/integrations/supabase/client.server").supabaseAdmin,
  "from" | "rpc"
>;

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const IDEMPOTENCY_PATTERN = /^[A-Za-z0-9._:-]{16,200}$/;

type PreparationResult = {
  status?: string;
  preparation_id?: string;
  payout_reference?: string;
  duplicate?: boolean;
};

export async function handleVendorPayoutPreparationPost(
  request: Request,
  database: PayoutPreparationDatabase,
): Promise<Response> {
  const auth = await verifyBearer(request);
  if ("error" in auth) return auth.error;

  const body: unknown = await request.json().catch(() => null);
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return jsonError(400, "Invalid payout preparation request.");
  }

  const input = body as Record<string, unknown>;
  const billId = typeof input["billId"] === "string" ? input["billId"].trim() : "";
  const idempotencyKey = request.headers.get("idempotency-key")?.trim() ?? "";
  if (!UUID_PATTERN.test(billId) || !IDEMPOTENCY_PATTERN.test(idempotencyKey)) {
    return jsonError(400, "A valid bill ID and Idempotency-Key are required.");
  }

  try {
    // Build a fresh query for each request; Supabase builders are mutable.
    const billQuery = database.from("split_bills");
    const { data: bill, error: billError } = await billQuery
      .select("id, creator_id, total_amount, currency, status, settlement_mode, settlement_status")
      .eq("id", billId)
      .maybeSingle();

    if (billError) {
      console.error("vendor payout preparation bill lookup failed");
      return jsonError(503, "Payout preparation is temporarily unavailable.");
    }
    if (!bill) return jsonError(404, "Vendor Split Bill not found.");
    if (bill.creator_id !== auth.userId) {
      return jsonError(403, "Only the bill creator can prepare this vendor payout.");
    }
    if (bill.settlement_mode !== "ngn_vendor" || bill.currency !== "NGN"
      || bill.status !== "open" || bill.settlement_status !== "funded") {
      return jsonError(409, "This vendor bill is not ready for payout preparation.");
    }

    const payoutReference = `F3SV-${randomUUID()}`;
    const { data, error } = await database.rpc("prepare_ngn_vendor_split_payout", {
      _bill_id: billId,
      _payout_reference: payoutReference,
      _idempotency_key: idempotencyKey,
      _prepared_by: auth.userId,
    });

    if (error || !data || typeof data !== "object" || Array.isArray(data)) {
      console.error("vendor payout preparation RPC failed");
      return jsonError(409, "The bill is not eligible for payout preparation. Confirm all participant payments are collected.");
    }

    const result = data as PreparationResult;
    if (!["prepared", "already_prepared"].includes(result.status ?? "")
      || typeof result.preparation_id !== "string"
      || typeof result.payout_reference !== "string") {
      console.error("vendor payout preparation RPC returned an invalid result");
      return jsonError(503, "Payout preparation could not be confirmed.");
    }

    return Response.json({
      preparation: {
        id: result.preparation_id,
        status: "prepared",
        payoutReference: result.payout_reference,
        amount: bill.total_amount,
        currency: "NGN",
        duplicate: result.duplicate === true || result.status === "already_prepared",
        submissionStatus: "not_submitted",
      },
    }, { headers: { "Cache-Control": "no-store" } });
  } catch {
    // Never expose database errors, provider details, or beneficiary account data.
    return jsonError(503, "Payout preparation is temporarily unavailable.");
  }
}

export const Route = createFileRoute("/api/split-bill/vendor-payout-preparation")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        // Keep the service-role client inside the server-only route boundary.
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        return handleVendorPayoutPreparationPost(request, supabaseAdmin);
      },
    },
  },
});
