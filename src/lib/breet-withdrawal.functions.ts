import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { minorUnits, decimalUnits } from "./transaction-fees";
import { BREET_STABLECOIN_NETWORKS, breetStablecoinTokenSchema } from "./breet-withdrawal-contract";

const createInput = z.object({
  idempotencyKey: z.string().uuid(),
  amountUsd: z.string().regex(/^\d{1,8}(\.\d{1,2})?$/),
  token: breetStablecoinTokenSchema,
  network: z.string().min(1).max(20),
  walletAddress: z.string().trim().min(20).max(200),
}).strict().superRefine((value, ctx) => {
  const allowed = BREET_STABLECOIN_NETWORKS[value.token] as readonly string[];
  if (!allowed.includes(value.network)) {
    ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["network"], message: "Unsupported Breet network for this token." });
  }
  try {
    if (minorUnits(value.amountUsd) < 500n || minorUnits(value.amountUsd) > 25_000_000n) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["amountUsd"], message: "Breet stablecoin withdrawal must be between $5 and $250,000." });
    }
  } catch {
    ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["amountUsd"], message: "Enter a valid USD amount with up to two decimal places." });
  }
});

const featureEnabled = () => process.env["BREET_STABLECOIN_WITHDRAWALS_ENABLED"] === "true"
  && process.env["BREET_ENV"] !== "production";

type WithdrawalRow = {
  id: string;
  external_id: string;
  provider_withdrawal_id: string | null;
  token: "USDT" | "USDC";
  network: string;
  amount_minor: number;
  payout_minor: number;
  status: string;
  tx_hash: string | null;
  created_at: string;
  updated_at: string;
};

export const createBreetStablecoinWithdrawal = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator(input => createInput.parse(input))
  .handler(async ({ data, context }) => {
    if (!featureEnabled()) return { status: "disabled" as const, message: "USDT/USDC withdrawals are not enabled." };

    const rate = await context.supabase.rpc("consume_rate_limit", {
      _bucket: "breet_withdrawal", _limit: 5, _window_seconds: 3600,
    });
    if (rate.error || rate.data !== true) throw new Error("Withdrawal limit reached. Try again later.");

    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const reserved = await (supabaseAdmin as any).rpc("reserve_breet_withdrawal", {
      _user_id: context.userId,
      _idempotency_key: data.idempotencyKey,
      _amount_minor: Number(minorUnits(data.amountUsd)),
      _token: data.token,
      _network: data.network,
      _wallet_address: data.walletAddress,
      _environment: "sandbox",
    });
    if (reserved.error) throw new Error("Could not reserve the withdrawal. No Breet request was sent.");
    const reservation = reserved.data as { status?: string; id?: string; external_id?: string; payout_minor?: number; state?: string };
    if (reservation.status !== "reserved") return { status: reservation.status ?? "unavailable" };

    try {
      const { submitBreetStablecoinWithdrawal } = await import("./breet-withdrawal-provider.server");
      const providerId = await submitBreetStablecoinWithdrawal({
        amountUsd: Number(reservation.payout_minor) / 100,
        walletAddress: data.walletAddress,
        token: data.token,
        network: data.network,
        externalId: String(reservation.external_id),
      });
      const marked = await (supabaseAdmin as any).rpc("mark_breet_withdrawal_submission", {
        _external_id: reservation.external_id,
        _outcome: "accepted",
        _provider_id: providerId,
        _reason: null,
      });
      if (marked.error) {
        // Provider accepted the request but local recording failed. Leave the
        // reservation pending for externalId reconciliation; never resubmit.
        return { status: "unknown" as const, reference: reservation.external_id };
      }
      return { status: "submitted" as const, reference: reservation.external_id };
    } catch {
      // Any network/timeout outcome may have reached Breet. Mark unknown and
      // require a provider lookup; never retry the POST automatically.
      await (supabaseAdmin as any).rpc("mark_breet_withdrawal_submission", {
        _external_id: reservation.external_id,
        _outcome: "unknown",
        _provider_id: null,
        _reason: "Provider submission outcome is unknown; reconcile by externalId.",
      });
      return { status: "unknown" as const, reference: reservation.external_id };
    }
  });

export const getMyBreetStablecoinWithdrawals = createServerFn({ method: "GET" })
  .middleware([requireSupabaseAuth])
  .handler(async ({ context }) => {
    const { data, error } = await (context.supabase as any)
      .from("breet_stablecoin_withdrawals")
      .select("id,external_id,token,network,amount_minor,payout_minor,status,tx_hash,created_at,updated_at")
      .eq("user_id", context.userId)
      .order("created_at", { ascending: false })
      .limit(50);
    if (error) return { rows: [] as WithdrawalRow[], unavailable: true };
    return { rows: (data ?? []) as WithdrawalRow[], unavailable: false };
  });

export const getMyBreetStablecoinWithdrawalStatus = createServerFn({ method: "GET" })
  .middleware([requireSupabaseAuth])
  .inputValidator(input => z.object({ withdrawalId: z.string().uuid() }).strict().parse(input))
  .handler(async ({ data, context }) => {
    if (!featureEnabled()) return { status: "disabled" as const };
    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const { data: row, error } = await (supabaseAdmin as any)
      .from("breet_stablecoin_withdrawals")
      .select("id,user_id,external_id,provider_withdrawal_id,status,token,network,wallet_address,payout_minor")
      .eq("id", data.withdrawalId)
      .eq("user_id", context.userId)
      .maybeSingle();
    if (error || !row) throw new Error("Withdrawal not found.");

    const { fetchBreetStablecoinWithdrawal } = await import("./breet-withdrawal-provider.server");
    const evidence = await fetchBreetStablecoinWithdrawal(row.provider_withdrawal_id ?? row.external_id);
    // Read-only verification endpoint. Financial finalization remains blocked
    // until the database evidence function is upgraded to reconcile Breet's
    // originalAmount, amount, payoutAmount and meta.feeBearer independently.
    const matches = evidence.externalId === row.external_id
      && evidence.meta.walletAddress === row.wallet_address
      && evidence.meta.token === row.token
      && evidence.meta.network === row.network
      && minorUnits(evidence.originalAmount.toFixed(2)) === BigInt(row.payout_minor);
    return {
      status: matches ? evidence.status : "review_required",
      reference: row.external_id,
      amount: decimalUnits(BigInt(row.payout_minor)),
      providerStatus: evidence.status,
      verified: matches,
      finalization: "disabled" as const,
    };
  });
