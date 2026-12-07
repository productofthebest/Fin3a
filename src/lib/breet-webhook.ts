import { z } from "zod";

export const BREET_WEBHOOK_ALLOWED_IPS = [
  "46.101.201.155",
  "46.101.225.109",
  "46.101.225.97",
  "46.101.225.251",
  "159.89.20.62",
] as const;

// Keep this list aligned with the event names documented by Breet.
// Unknown future events are retained as untracked evidence, never transaction state.
export const BREET_WEBHOOK_DOCUMENTED_EVENTS = [
  "trade.pending",
  "trade.completed",
  "trade.flagged",
  "trade.deleted",
  "trade.settlement.failed",
  "trade.address.created",
  "withdrawal.pending",
  "withdrawal.processing",
  "withdrawal.completed",
  "withdrawal.reversed",
  "withdrawal.rejected",
] as const;

const BREET_TRANSACTION_EVENTS = new Set<string>([
  "trade.pending",
  "trade.completed",
  "trade.flagged",
  "trade.deleted",
  "trade.settlement.failed",
  "withdrawal.pending",
  "withdrawal.processing",
  "withdrawal.completed",
  "withdrawal.reversed",
  "withdrawal.rejected",
]);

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
  if (!BREET_TRANSACTION_EVENTS.has(event)) return null;
  return event.startsWith("trade.") ? "trade" : "withdrawal";
}
