import { z } from "zod";

export const BREET_WEBHOOK_ALLOWED_IPS = [
  "46.101.201.155",
  "46.101.225.109",
  "46.101.225.97",
  "46.101.225.251",
  "159.89.20.62",
] as const;

export const breetWebhookPayloadSchema = z.object({
  event: z.string().min(1).max(80),
  eventId: z.string().min(1).max(160),
  eventTime: z.string().datetime({ offset: true }),
  id: z.string().min(1).max(160).optional(),
}).passthrough();

export type BreetWebhookPayload = z.infer<typeof breetWebhookPayloadSchema>;

export function isAllowedBreetSourceIp(value: string | null | undefined): value is typeof BREET_WEBHOOK_ALLOWED_IPS[number] {
  return Boolean(value && (BREET_WEBHOOK_ALLOWED_IPS as readonly string[]).includes(value.trim()));
}

export function isBreetTerminalEvent(event: string): boolean {
  return [
    "trade.completed",
    "trade.deleted",
    "trade.settlement.failed",
    "withdrawal.completed",
    "withdrawal.reversed",
    "withdrawal.rejected",
  ].includes(event);
}

export function breetEventKind(event: string): "trade" | "withdrawal" | null {
  if (event.startsWith("trade.") && event !== "trade.address.created") return "trade";
  if (event.startsWith("withdrawal.")) return "withdrawal";
  return null;
}
