import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { minorUnits } from "./transaction-fees";
import { BREET_STABLECOIN_NETWORKS, breetStablecoinTokenSchema } from "./breet-withdrawal-contract";
import { reconcileBreetWithdrawal } from "./breet-withdrawal-reconciliation";

const createInput = z.object({
  idempotencyKey: z.string().uuid(),
  amountUsd: z.string().regex(/^\d{1,12}(\.\d{1,2})?$/),
  token: breetStablecoinTokenSchema,
  network: z.string().min(1).max(20),
  walletAddress: z.string().trim().min(20).max(200),
}).strict().superRefine((value, ctx) => {
  const allowed = BREET_STABLECOIN_NETWORKS[value.token] as readonly string[];
  if (!allowed.includes(value.network)) {
    ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["network"], message: "Unsupported Breet network for this token." });
  }
  try {
    if (minorUnits(value.amountUsd) <= 0n) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["amountUsd"], message: "Amount must be greater than zero." });
    }
  } catch {
    ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["amountUsd"], message: "Enter a valid USD amount with up to two decimal places." });
  }
});

const sandboxSubmissionEnabled = () => process.env["BREET_STABLECOIN_WITHDRAWALS_ENABLED"] === "true"
  && process.env["BREET_ENV"] === "sandbox";

// A per-user wallet reservation does not protect the pooled Breet business
// USD balance across different Fin3a users. Keep every submission blocked until
// global treasury reservation, account balance checks and fee-bearer snapshots
// are implemented and tested at database level.
const BREET_TREASURY_RESERVATION_READY = false;

type WithdrawalRow = {
  id: string;
  external_id: string;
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
  .handler(async () => {
    if (!sandboxSubmissionEnabled() || !BREET_TREASURY_RESERVATION_READY) {
      return {
        status: "disabled" as const,
        message: "USDT/USDC withdrawals remain disabled until global Breet treasury funding and fee-bearer reconciliation are implemented.",
      };
    }
    // Deliberately no provider submission path is reachable until the global
    // treasury guard above is reviewed and changed in a separate approved PR.
    return { status: "disabled" as const };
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
    const { isBreetReadOnlyProviderConfigured } = await import("./breet-withdrawal-provider.server");
    if (!isBreetReadOnlyProviderConfigured()) return { status: "disabled" as const };
    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const { data: row, error } = await (supabaseAdmin as any)
      .from("breet_stablecoin_withdrawals")
      .select("id,user_id,external_id,provider_withdrawal_id,status,token,network,wallet_address,amount_minor,payout_minor")
      .eq("id", data.withdrawalId)
      .eq("user_id", context.userId)
      .maybeSingle();
    if (error || !row) throw new Error("Withdrawal not found.");

    const { fetchBreetStablecoinWithdrawal } = await import("./breet-withdrawal-provider.server");
    const evidence = await fetchBreetStablecoinWithdrawal(row.provider_withdrawal_id ?? row.external_id);
    const reconciliation = reconcileBreetWithdrawal(evidence, {
      externalId: row.external_id,
      requestedAmountMinor: BigInt(row.amount_minor),
      walletAddress: row.wallet_address,
      token: row.token,
      network: row.network,
    });

    // Read-only evidence inspection only. This function never posts ledger
    // entries or finalizes a withdrawal.
    return {
      status: reconciliation.verified ? evidence.status : "review_required",
      reference: row.external_id,
      providerStatus: evidence.status,
      verified: reconciliation.verified,
      verificationReason: reconciliation.verified ? null : reconciliation.reason,
      finalization: "disabled" as const,
    };
  });

/** Read-only current Breet network-fee and fee-bearer configuration for an
 * authenticated customer quote. This endpoint never reserves funds or submits. */
export const getBreetStablecoinWithdrawalPricing = createServerFn({ method: "GET" })
  .middleware([requireSupabaseAuth])
  .handler(async () => {
    const { fetchBreetStablecoinWithdrawalPricing, isBreetReadOnlyProviderConfigured } =
      await import("./breet-withdrawal-provider.server");
    if (!isBreetReadOnlyProviderConfigured()) {
      return { available: false as const, reason: "provider_not_configured" as const };
    }
    const pricing = await fetchBreetStablecoinWithdrawalPricing();
    return { available: true as const, ...pricing };
  });
