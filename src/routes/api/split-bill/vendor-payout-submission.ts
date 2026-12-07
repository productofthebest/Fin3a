import { createFileRoute } from "@tanstack/react-router";
import { randomUUID } from "node:crypto";
import { jsonError, verifyBearer } from "@/lib/api-auth.server";

export type VendorPayoutSubmissionDatabase = Pick<
  typeof import("@/integrations/supabase/client.server").supabaseAdmin,
  "from" | "rpc"
>;

import {
  disabledVendorSettlementProvider,
  type VendorSettlementProvider,
  type VendorSettlementProviderResult,
} from "@/lib/vendor-settlement-provider.server";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const IDEMPOTENCY_PATTERN = /^[A-Za-z0-9._:-]{16,200}$/;

type AttemptResult = {
  status?: string;
  attempt_id?: string;
  attempt_status?: string;
  provider_reference?: string;
};

async function transition(
  database: VendorPayoutSubmissionDatabase,
  attemptId: string,
  status: string,
  evidence: Record<string, unknown> = {},
) {
  return database.rpc("transition_ngn_vendor_payout_attempt", {
    _attempt_id: attemptId,
    _next_status: status,
    _provider_reference: evidence["providerReference"] ?? null,
    _currency: evidence["currency"] ?? null,
    _amount: evidence["amount"] ?? null,
    _provider_transfer_id: evidence["transferId"] ?? null,
    _error_code: evidence["errorCode"] ?? null,
    _reconciliation: evidence["reconciliation"] === true,
  });
}

export async function handleVendorPayoutSubmissionPost(
  request: Request,
  database: VendorPayoutSubmissionDatabase,
  provider: VendorSettlementProvider,
): Promise<Response> {
  const auth = await verifyBearer(request);
  if ("error" in auth) return auth.error;

  const body: unknown = await request.json().catch(() => null);
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return jsonError(400, "Invalid vendor payout submission request.");
  }
  const input = body as Record<string, unknown>;
  const preparationId = typeof input["preparationId"] === "string" ? input["preparationId"].trim() : "";
  const idempotencyKey = request.headers.get("idempotency-key")?.trim() ?? "";
  if (!UUID_PATTERN.test(preparationId) || !IDEMPOTENCY_PATTERN.test(idempotencyKey)) {
    return jsonError(400, "A valid preparation ID and Idempotency-Key are required.");
  }

  try {
    const prepQuery = database.from("split_bill_vendor_payout_preparations");
    const { data: preparation, error: prepError } = await prepQuery
      .select("id,bill_id,settlement_id,beneficiary_id,payout_reference,amount,currency,prepared_by")
      .eq("id", preparationId).maybeSingle();
    if (prepError) return jsonError(503, "Vendor payout preparation is temporarily unavailable.");
    if (!preparation) return jsonError(404, "Vendor payout preparation not found.");

    const billQuery = database.from("split_bills");
    const { data: bill, error: billError } = await billQuery
      .select("id,creator_id,settlement_mode,currency,status,settlement_status")
      .eq("id", preparation.bill_id).maybeSingle();
    if (billError || !bill) return jsonError(404, "Vendor Split Bill not found.");
    if (bill.creator_id !== auth.userId || preparation.prepared_by !== auth.userId) {
      return jsonError(403, "Only the bill creator can submit this vendor payout.");
    }
    if (bill.settlement_mode !== "ngn_vendor" || bill.currency !== "NGN"
      || bill.status !== "open" || bill.settlement_status !== "funded"
      || preparation.currency !== "NGN") {
      return jsonError(409, "This vendor payout is not eligible for submission.");
    }

    const settlementQuery = database.from("split_bill_settlements");
    const { data: settlement, error: settlementError } = await settlementQuery
      .select("id,bill_id,status,currency,expected_amount,vendor_beneficiary_id")
      .eq("id", preparation.settlement_id).maybeSingle();
    if (settlementError || !settlement || settlement.bill_id !== bill.id
      || settlement.status !== "funded" || settlement.currency !== "NGN"
      || settlement.expected_amount !== preparation.amount
      || settlement.vendor_beneficiary_id !== preparation.beneficiary_id) {
      return jsonError(409, "The prepared settlement relationship could not be verified.");
    }

    const beneficiaryQuery = database.from("split_bill_vendor_beneficiaries");
    const { data: beneficiary, error: beneficiaryError } = await beneficiaryQuery
      .select("id,bill_id,created_by,verification_status,verified_at")
      .eq("id", preparation.beneficiary_id).maybeSingle();
    if (beneficiaryError || !beneficiary || beneficiary.id !== settlement.vendor_beneficiary_id
      || beneficiary.bill_id !== bill.id || beneficiary.created_by !== bill.creator_id
      || beneficiary.verification_status !== "verified" || !beneficiary.verified_at) {
      return jsonError(409, "The prepared vendor beneficiary is no longer verified.");
    }

    // Production is deliberately fail-closed until a separately reviewed provider integration is approved.
    if (!provider.enabled) return jsonError(503, "Vendor payout submission is disabled.");

    const providerReference = `F3SV-${randomUUID()}`;
    const { data: attemptData, error: attemptError } = await database.rpc(
      "create_ngn_vendor_payout_attempt",
      {
        _preparation_id: preparation.id,
        _provider_reference: providerReference,
        _idempotency_key: idempotencyKey,
      },
    );
    if (attemptError || !attemptData || typeof attemptData !== "object" || Array.isArray(attemptData)) {
      return jsonError(409, "A vendor payout attempt could not be secured.");
    }
    const attempt = attemptData as AttemptResult;
    if (typeof attempt.attempt_id !== "string" || typeof attempt.provider_reference !== "string") {
      return jsonError(503, "The vendor payout attempt could not be confirmed.");
    }
    if (attempt.status === "attempt_exists" || attempt.attempt_status !== "queued") {
      return Response.json({
        attempt: { id: attempt.attempt_id, status: attempt.attempt_status, duplicate: true },
      }, { status: 202, headers: { "Cache-Control": "no-store" } });
    }

    // The database row lock and queued -> submitting transition elect exactly one caller.
    const claimed = await transition(database, attempt.attempt_id, "submitting");
    if (claimed.error) {
      return Response.json({ attempt: { id: attempt.attempt_id, status: "in_progress", duplicate: true } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }

    let result: VendorSettlementProviderResult;
    try {
      result = await provider.submit({
        providerReference: attempt.provider_reference,
        amount: Number(preparation.amount),
        currency: "NGN",
        beneficiaryId: preparation.beneficiary_id,
      });
    } catch {
      const { error: transitionError } = await transition(database, attempt.attempt_id, "unknown", { errorCode: "PROVIDER_OUTCOME_UNKNOWN" });
      if (transitionError) return jsonError(503, "Provider outcome is unknown and could not be recorded; reconciliation is required.");
      return Response.json({ attempt: { id: attempt.attempt_id, status: "unknown" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }

    if (!result || typeof result !== "object"
      || !["successful", "pending", "rejected", "unknown"].includes(result.outcome)) {
      const { error: transitionError } = await transition(database, attempt.attempt_id, "unknown", { errorCode: "MALFORMED_PROVIDER_RESULT" });
      if (transitionError) return jsonError(503, "Malformed provider outcome could not be recorded; reconciliation is required.");
      return Response.json({ attempt: { id: attempt.attempt_id, status: "unknown" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }

    if (result.outcome === "rejected") {
      const errorCode = /^[A-Z0-9_]{1,64}$/.test(result.errorCode) ? result.errorCode : "PROVIDER_REJECTED";
      const { error: transitionError } = await transition(database, attempt.attempt_id, "failed", { errorCode });
      if (transitionError) return jsonError(503, "Provider rejection could not be recorded; reconciliation is required.");
      return Response.json({ attempt: { id: attempt.attempt_id, status: "failed", errorCode } },
        { status: 409, headers: { "Cache-Control": "no-store" } });
    }
    if (result.outcome === "unknown") {
      const errorCode = /^[A-Z0-9_]{1,64}$/.test(result.errorCode) ? result.errorCode : "PROVIDER_OUTCOME_UNKNOWN";
      const { error: transitionError } = await transition(database, attempt.attempt_id, "unknown", { errorCode });
      if (transitionError) return jsonError(503, "Unknown provider outcome could not be recorded; reconciliation is required.");
      return Response.json({ attempt: { id: attempt.attempt_id, status: "unknown" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }
    if (result.outcome === "pending") {
      const { error: transitionError } = await transition(database, attempt.attempt_id, "pending");
      if (transitionError) return jsonError(503, "Pending provider outcome could not be recorded; reconciliation is required.");
      return Response.json({ attempt: { id: attempt.attempt_id, status: "pending" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }

    if (result.providerReference !== attempt.provider_reference || result.currency !== "NGN"
      || result.amount !== Number(preparation.amount) || typeof result.transferId !== "string" || !result.transferId.trim()) {
      const { error: transitionError } = await transition(database, attempt.attempt_id, "unknown", { errorCode: "PROVIDER_EVIDENCE_MISMATCH" });
      if (transitionError) return jsonError(503, "Mismatched provider evidence could not be recorded; reconciliation is required.");
      return Response.json({ attempt: { id: attempt.attempt_id, status: "unknown" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }
    const { error: successError } = await transition(database, attempt.attempt_id, "successful", {
      providerReference: result.providerReference,
      currency: result.currency,
      amount: result.amount,
      transferId: result.transferId,
    });
    if (successError) return jsonError(503, "Verified vendor payout result could not be recorded.");
    return Response.json({ attempt: { id: attempt.attempt_id, status: "successful" } },
      { headers: { "Cache-Control": "no-store" } });
  } catch {
    // Do not log or return beneficiary data, credentials, or raw provider responses.
    return jsonError(503, "Vendor payout submission is temporarily unavailable.");
  }
}

export const Route = createFileRoute("/api/split-bill/vendor-payout-submission")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        return handleVendorPayoutSubmissionPost(request, supabaseAdmin, disabledVendorSettlementProvider);
      },
    },
  },
});


export async function handleVendorPayoutReconciliationPost(
  request: Request,
  database: VendorPayoutSubmissionDatabase,
  provider: VendorSettlementProvider,
): Promise<Response> {
  const auth = await verifyBearer(request);
  if ("error" in auth) return auth.error;
  const body: unknown = await request.json().catch(() => null);
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return jsonError(400, "Invalid vendor payout reconciliation request.");
  }
  const attemptId = typeof (body as Record<string, unknown>)["attemptId"] === "string"
    ? String((body as Record<string, unknown>)["attemptId"]).trim() : "";
  if (!UUID_PATTERN.test(attemptId)) return jsonError(400, "A valid attempt ID is required.");
  if (!provider.enabled || !provider.reconcile) return jsonError(503, "Vendor payout reconciliation is disabled.");

  try {
    const attemptQuery = database.from("split_bill_vendor_payout_attempts");
    const { data: attempt, error: attemptError } = await attemptQuery
      .select("id,preparation_id,provider_reference,status").eq("id", attemptId).maybeSingle();
    if (attemptError || !attempt) return jsonError(404, "Vendor payout attempt not found.");
    if (!["submitting", "pending", "unknown"].includes(attempt.status)) {
      return jsonError(409, "Only pending or unknown payout attempts can be reconciled.");
    }
    const prepQuery = database.from("split_bill_vendor_payout_preparations");
    const { data: preparation, error: prepError } = await prepQuery
      .select("id,bill_id,amount,currency,prepared_by").eq("id", attempt.preparation_id).maybeSingle();
    if (prepError || !preparation) return jsonError(404, "Vendor payout preparation not found.");
    const billQuery = database.from("split_bills");
    const { data: bill, error: billError } = await billQuery
      .select("id,creator_id").eq("id", preparation.bill_id).maybeSingle();
    if (billError || !bill) return jsonError(404, "Vendor Split Bill not found.");
    if (bill.creator_id !== auth.userId || preparation.prepared_by !== auth.userId) {
      return jsonError(403, "Only the bill creator can reconcile this vendor payout.");
    }

    let result: VendorSettlementProviderResult;
    try {
      // Always query the original provider reference; reconciliation never submits a transfer.
      result = await provider.reconcile({ providerReference: attempt.provider_reference });
    } catch {
      const { error: transitionError } = await transition(database, attempt.id, "unknown", { errorCode: "RECONCILIATION_OUTCOME_UNKNOWN", reconciliation: true });
      if (transitionError) return jsonError(503, "Reconciliation outcome could not be recorded.");
      return Response.json({ attempt: { id: attempt.id, status: "unknown" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }
    if (result.outcome === "unknown") {
      const errorCode = /^[A-Z0-9_]{1,64}$/.test(result.errorCode) ? result.errorCode : "RECONCILIATION_OUTCOME_UNKNOWN";
      const { error: transitionError } = await transition(database, attempt.id, "unknown", { errorCode, reconciliation: true });
      if (transitionError) return jsonError(503, "Reconciliation outcome could not be recorded.");
      return Response.json({ attempt: { id: attempt.id, status: "unknown" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }
    if (result.outcome === "pending") {
      const { error } = await transition(database, attempt.id, "pending", { reconciliation: true });
      if (error) return jsonError(503, "Payout reconciliation could not be recorded.");
      return Response.json({ attempt: { id: attempt.id, status: "pending" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }
    if (result.outcome === "rejected") {
      const errorCode = /^[A-Z0-9_]{1,64}$/.test(result.errorCode) ? result.errorCode : "PROVIDER_REJECTED";
      const { error } = await transition(database, attempt.id, "failed", { errorCode, reconciliation: true });
      if (error) return jsonError(503, "Payout reconciliation could not be recorded.");
      return Response.json({ attempt: { id: attempt.id, status: "failed", errorCode } },
        { status: 409, headers: { "Cache-Control": "no-store" } });
    }
    if (result.providerReference !== attempt.provider_reference || result.currency !== preparation.currency
      || result.currency !== "NGN" || result.amount !== Number(preparation.amount)
      || typeof result.transferId !== "string" || !result.transferId.trim()) {
      const { error: transitionError } = await transition(database, attempt.id, "unknown", {
        errorCode: "RECONCILIATION_EVIDENCE_MISMATCH", reconciliation: true,
      });
      if (transitionError) return jsonError(503, "Mismatched reconciliation evidence could not be recorded.");
      return Response.json({ attempt: { id: attempt.id, status: "unknown" } },
        { status: 202, headers: { "Cache-Control": "no-store" } });
    }
    const { error } = await transition(database, attempt.id, "successful", {
      providerReference: result.providerReference, currency: result.currency,
      amount: result.amount, transferId: result.transferId, reconciliation: true,
    });
    if (error) return jsonError(503, "Verified payout reconciliation could not be recorded.");
    return Response.json({ attempt: { id: attempt.id, status: "successful" } },
      { headers: { "Cache-Control": "no-store" } });
  } catch {
    return jsonError(503, "Vendor payout reconciliation is temporarily unavailable.");
  }
}

export const ReconciliationRoute = createFileRoute("/api/split-bill/vendor-payout-reconciliation")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        return handleVendorPayoutReconciliationPost(request, supabaseAdmin, disabledVendorSettlementProvider);
      },
    },
  },
});
