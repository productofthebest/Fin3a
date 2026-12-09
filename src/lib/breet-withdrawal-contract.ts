import { z } from "zod";

/**
 * Contract types are intentionally limited to Breet's published crypto
 * withdrawal and fetch-withdrawal examples. Unknown fields are tolerated on
 * provider responses because Breet may extend its payload without breaking us.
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
}).passthrough();

export const breetWithdrawalLookupResponseSchema = z.object({
  success: z.literal(true),
  data: z.object({
    id: z.string().min(1),
    amount: z.number().nonnegative().finite(),
    originalAmount: z.number().positive().finite(),
    currency: z.literal("usd"),
    status: breetWithdrawalStatusSchema,
    reference: z.string().min(1),
    externalId: z.string().min(1),
    fee: z.number().nonnegative().finite(),
    txHash: z.string().optional(),
    meta: breetWithdrawalMetaSchema,
    reason: z.string().optional(),
    createdAt: z.string().datetime({ offset: true }).optional(),
    updatedAt: z.string().datetime({ offset: true }).optional(),
  }).passthrough(),
}).passthrough();

export const breetWithdrawalWebhookSchema = z.object({
  id: z.string().min(1),
  event: z.enum([
    "withdrawal.pending",
    "withdrawal.processing",
    "withdrawal.completed",
    "withdrawal.reversed",
    "withdrawal.rejected",
  ]),
  eventId: z.string().min(1),
  eventTime: z.string().datetime({ offset: true }),
  amount: z.number().nonnegative().finite(),
  originalAmount: z.number().positive().finite(),
  currency: z.literal("usd"),
  status: breetWithdrawalStatusSchema,
  reference: z.string().min(1),
  externalId: z.string().min(1),
  fee: z.number().nonnegative().finite(),
  payoutAmount: z.number().nonnegative().finite().optional(),
  txHash: z.string().optional(),
  meta: breetWithdrawalMetaSchema,
  reason: z.string().optional(),
}).passthrough();

export type BreetStablecoinToken = z.infer<typeof breetStablecoinTokenSchema>;
export type BreetWithdrawalStatus = z.infer<typeof breetWithdrawalStatusSchema>;
export type BreetWithdrawalLookup = z.infer<typeof breetWithdrawalLookupResponseSchema>["data"];
export type BreetWithdrawalWebhook = z.infer<typeof breetWithdrawalWebhookSchema>;
