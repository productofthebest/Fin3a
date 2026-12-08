import { createFileRoute } from "@tanstack/react-router";
import { jsonError, verifyBearer } from "@/lib/api-auth.server";

export type VendorPayoutFinalizationDatabase = Pick<
  typeof import("@/integrations/supabase/client.server").supabaseAdmin,
  "from" | "rpc"
>;

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

type FinalizationAttempt = {
  id: string;
  preparation_id: string;
  status: string;
  provider_reference: string | null;
  provider_transfer_id: string | null;
  successful_at: string | null;
};

type FinalizationPreparation = {
  id: string;
  bill_id: string;
  settlement_id: string;
  beneficiary_id: string;
  amount: number | string;
  currency: string;
  prepared_by: string;
};

type FinalizationBill = {
  id: string;
  creator_id: string;
  total_amount: number | string;
  currency: string;
  status: string;
  settlement_mode: string;
  settlement_status: string;
};

type FinalizationSettlement = {
  id: string;
  bill_id: string;
  status: string;
  currency: string;
  expected_amount: number | string;
  collected_amount: number | string;
  vendor_beneficiary_id: string | null;
  payout_reference: string | null;
  provider_transfer_id: string | null;
  completed_at: string | null;
};

function samePositiveAmount(...values: Array<number | string | null | undefined>): boolean {
  if (values.length < 2 || values.some((value) => value === null || value === undefined || value === "")) {
    return false;
  }
  const amounts = values.map(Number);
  return amounts[0] !== undefined && amounts[0] > 0
    && amounts.every((amount) => Number.isFinite(amount) && amount === amounts[0]);
}

function isSameCompletedPayout(
  settlement: FinalizationSettlement | null,
  bill: FinalizationBill | null,
  attempt: FinalizationAttempt,
): boolean {
  return Boolean(
    settlement && bill
    && settlement.status === "completed"
    && settlement.completed_at
    && bill.settlement_status === "completed"
    && settlement.payout_reference === attempt.provider_reference
    && settlement.provider_transfer_id === attempt.provider_transfer_id,
  );
}

export async function handleVendorPayoutFinalizationPost(
  request: Request,
  database: VendorPayoutFinalizationDatabase,
): Promise<Response> {
  const auth = await verifyBearer(request);
  if ("error" in auth) return auth.error;

  const body: unknown = await request.json().catch(() => null);
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return jsonError(400, "Invalid vendor payout finalization request.");
  }
  const attemptId = typeof (body as Record<string, unknown>)["attemptId"] === "string"
    ? String((body as Record<string, unknown>)["attemptId"]).trim() : "";
  if (!UUID_PATTERN.test(attemptId)) return jsonError(400, "A valid payout attempt ID is required.");

  try {
    const attemptQuery = database.from("split_bill_vendor_payout_attempts");
    const { data: attempt, error: attemptError } = await attemptQuery
      .select("id,preparation_id,status,provider_reference,provider_transfer_id,successful_at")
      .eq("id", attemptId).maybeSingle() as { data: FinalizationAttempt | null; error: unknown };
    if (attemptError) return jsonError(503, "Vendor payout finalization is temporarily unavailable.");
    if (!attempt) return jsonError(404, "Vendor payout attempt not found.");
    if (attempt.status !== "successful" || !attempt.successful_at
      || typeof attempt.provider_reference !== "string" || !attempt.provider_reference.trim()
      || typeof attempt.provider_transfer_id !== "string" || !attempt.provider_transfer_id.trim()) {
      return jsonError(409, "Only a verified successful payout attempt can be finalized.");
    }

    const preparationQuery = database.from("split_bill_vendor_payout_preparations");
    const { data: preparation, error: preparationError } = await preparationQuery
      .select("id,bill_id,settlement_id,beneficiary_id,amount,currency,prepared_by")
      .eq("id", attempt.preparation_id).maybeSingle() as { data: FinalizationPreparation | null; error: unknown };
    if (preparationError) return jsonError(503, "Vendor payout preparation is temporarily unavailable.");
    if (!preparation) return jsonError(404, "Vendor payout preparation not found.");

    const billQuery = database.from("split_bills");
    const { data: bill, error: billError } = await billQuery
      .select("id,creator_id,total_amount,currency,status,settlement_mode,settlement_status")
      .eq("id", preparation.bill_id).maybeSingle() as { data: FinalizationBill | null; error: unknown };
    if (billError) return jsonError(503, "Vendor Split Bill is temporarily unavailable.");
    if (!bill) return jsonError(404, "Vendor Split Bill not found.");
    if (bill.creator_id !== auth.userId || preparation.prepared_by !== auth.userId) {
      return jsonError(403, "Only the bill creator can finalize this vendor payout.");
    }

    const settlementQuery = database.from("split_bill_settlements");
    const { data: settlement, error: settlementError } = await settlementQuery
      .select("id,bill_id,status,currency,expected_amount,collected_amount,vendor_beneficiary_id,payout_reference,provider_transfer_id,completed_at")
      .eq("id", preparation.settlement_id).maybeSingle() as { data: FinalizationSettlement | null; error: unknown };
    if (settlementError) return jsonError(503, "Vendor settlement is temporarily unavailable.");
    if (!settlement) return jsonError(404, "Vendor settlement not found.");

    if (settlement.bill_id !== bill.id
      || preparation.bill_id !== bill.id
      || preparation.settlement_id !== settlement.id
      || preparation.beneficiary_id !== settlement.vendor_beneficiary_id
      || preparation.currency !== "NGN"
      || settlement.currency !== "NGN"
      || bill.currency !== "NGN"
      || bill.settlement_mode !== "ngn_vendor"
      || !samePositiveAmount(preparation.amount, settlement.expected_amount, settlement.collected_amount, bill.total_amount)) {
      return jsonError(409, "The payout preparation does not match the funded NGN settlement.");
    }

    // Safe retries return success only when both records already reflect this exact
    // successful provider attempt. No provider call or direct table update occurs here.
    if (isSameCompletedPayout(settlement, bill, attempt)) {
      return Response.json({ finalization: { settlementId: settlement.id, attemptId: attempt.id, status: "completed", duplicate: true } },
        { headers: { "Cache-Control": "no-store" } });
    }

    if (settlement.status !== "funded" || settlement.completed_at
      || bill.status !== "open" || bill.settlement_status !== "funded") {
      return jsonError(409, "This vendor settlement is not eligible for finalization.");
    }

    const { data: result, error: finalizationError } = await database.rpc(
      "finalize_ngn_vendor_split_settlement",
      { _settlement_id: settlement.id, _attempt_id: attempt.id },
    );
    if (finalizationError || !result || typeof result !== "object" || Array.isArray(result)
      || (result as Record<string, unknown>)["status"] !== "completed"
      || (result as Record<string, unknown>)["settlement_id"] !== settlement.id
      || (result as Record<string, unknown>)["attempt_id"] !== attempt.id) {
      // Another request may have won the database row lock. Re-read both records
      // and accept only an exact match to this attempt's unique provider evidence.
      const [settlementAfter, billAfter] = await Promise.all([
        database.from("split_bill_settlements")
          .select("id,bill_id,status,currency,expected_amount,collected_amount,vendor_beneficiary_id,payout_reference,provider_transfer_id,completed_at")
          .eq("id", settlement.id).maybeSingle(),
        database.from("split_bills")
          .select("id,creator_id,total_amount,currency,status,settlement_mode,settlement_status")
          .eq("id", bill.id).maybeSingle(),
      ]);
      if (!settlementAfter.error && !billAfter.error
        && isSameCompletedPayout(settlementAfter.data as FinalizationSettlement | null,
          billAfter.data as FinalizationBill | null, attempt)) {
        return Response.json({ finalization: { settlementId: settlement.id, attemptId: attempt.id, status: "completed", duplicate: true } },
          { headers: { "Cache-Control": "no-store" } });
      }
      return jsonError(409, "The guarded vendor settlement finalization could not be confirmed.");
    }

    return Response.json({
      finalization: { settlementId: settlement.id, attemptId: attempt.id, status: "completed", duplicate: false },
    }, { headers: { "Cache-Control": "no-store" } });
  } catch {
    return jsonError(503, "Vendor payout finalization is temporarily unavailable.");
  }
}

export const Route = createFileRoute("/api/split-bill/vendor-payout-finalization")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        return handleVendorPayoutFinalizationPost(request, supabaseAdmin);
      },
    },
  },
});
