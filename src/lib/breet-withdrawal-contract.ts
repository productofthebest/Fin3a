import { z } from "zod";

/**
 * Breet's published stablecoin withdrawal contract.
 * Request acceptance is not settlement: callers must fetch the withdrawal by
 * provider ID/externalId and reconcile the complete provider evidence.
 */
export const BREET_STABLECOIN_NETWORKS = {
  USDT: ["ERC20", "BSC", "SOL", "TRC20", "TON"],
  USDC: ["ERC20", "BSC", "SOL", "BASE", "POLYGON"],
} as const;

export const breetStablecoinTokenSchema = z.enum(["USDT", "USDC"]);
export const breetWithdrawalStatusSchema = z.enum([
  "pending",
  "processing",
  "completed",
  "reversed",
  "rejected",
]);
export const breetWithdrawalEventSchema = z.enum([
  "withdrawal.pending",
  "withdrawal.processing",
  "withdrawal.completed",
  "withdrawal.reversed",
  "withdrawal.rejected",
]);
export const breetFeeBearerSchema = z.enum(["user", "business"]);

export const breetStablecoinWithdrawalRequestSchema = z.object({
  amount: z.number().positive().finite().multipleOf(0.01),
  pin: z.string().min(1),
  walletAddress: z.string().min(1).max(200),
  token: breetStablecoinTokenSchema,
  network: z.string().min(1),
  externalId: z.string().min(1).max(120),
}).strict().superRefine((value, ctx) => {
  const allowed = BREET_STABLECOIN_NETWORKS[value.token] as readonly string[];
  if (!allowed.includes(value.network)) {
    ctx.addIssue({
      code: z.ZodIssueCode.custom,
      path: ["network"],
      message: "Network is not documented for the selected stablecoin.",
    });
  }
});

export const breetWithdrawalSubmitResponseSchema = z.object({
  success: z.literal(true),
  data: z.object({ id: z.string().min(1) }),
}).passthrough();

const breetWithdrawalMetaSchema = z.object({
  walletAddress: z.string().min(1),
  network: z.string().min(1),
  token: breetStablecoinTokenSchema,
  type: z.literal("address"),
  assetId: z.string().optional(),
  txLink: z.string().optional(),
  feeBearer: breetFeeBearerSchema.optional(),
  cryptoAmountRate: z.number().nonnegative().finite().optional(),
  cryptoAmount: z.number().nonnegative().finite().optional(),
  amountUsd: z.number().nonnegative().finite().optional(),
}).passthrough();

const breetWithdrawalDataSchema = z.object({
  id: z.string().min(1),
  amount: z.number().nonnegative().finite(),
  originalAmount: z.number().nonnegative().finite(),
  payoutAmount: z.number().nonnegative().finite().optional(),
  currency: z.literal("usd"),
  status: breetWithdrawalStatusSchema,
  reference: z.string().min(1),
  externalId: z.string().min(1),
  fee: z.number().nonnegative().finite(),
  feeCrypto: z.number().nonnegative().finite().optional(),
  cryptoAmount: z.number().nonnegative().finite().optional(),
  txHash: z.string().optional(),
  meta: breetWithdrawalMetaSchema,
  reason: z.string().optional(),
  createdAt: z.string().datetime({ offset: true }).optional(),
  updatedAt: z.string().datetime({ offset: true }).optional(),
}).passthrough();

export const breetWithdrawalLookupResponseSchema = z.object({
  success: z.literal(true),
  data: breetWithdrawalDataSchema,
}).passthrough();

export const breetWithdrawalWebhookSchema = z.object({
  id: z.string().min(1),
  event: breetWithdrawalEventSchema,
  eventId: z.string().min(1),
  eventTime: z.string().datetime({ offset: true }),
  amount: z.number().nonnegative().finite(),
  originalAmount: z.number().nonnegative().finite(),
  payoutAmount: z.number().nonnegative().finite().optional(),
  currency: z.literal("usd"),
  status: breetWithdrawalStatusSchema,
  reference: z.string().min(1),
  externalId: z.string().min(1).optional(),
  fee: z.number().nonnegative().finite(),
  cryptoAmount: z.number().nonnegative().finite().optional(),
  feeCrypto: z.number().nonnegative().finite().optional(),
  txHash: z.string().optional(),
  meta: breetWithdrawalMetaSchema,
  reason: z.string().optional(),
}).passthrough().superRefine((event, ctx) => {
  const expectedStatus = event.event.slice("withdrawal.".length);
  if (event.status !== expectedStatus) {
    ctx.addIssue({
      code: z.ZodIssueCode.custom,
      path: ["status"],
      message: "Webhook event and status do not agree.",
    });
  }
});

export type BreetStablecoinToken = z.infer<typeof breetStablecoinTokenSchema>;
export type BreetWithdrawalStatus = z.infer<typeof breetWithdrawalStatusSchema>;
export type BreetWithdrawalLookup = z.infer<typeof breetWithdrawalLookupResponseSchema>["data"];
export type BreetWithdrawalWebhook = z.infer<typeof breetWithdrawalWebhookSchema>;
