import { createFileRoute } from "@tanstack/react-router";
import { breetWebhookReadiness, handleBreetWebhook } from "@/lib/breet-webhook.server";

export const Route = createFileRoute("/api/public/breet-webhook")({
  server: {
    handlers: {
      GET: () => Response.json(breetWebhookReadiness(), { headers: { "Cache-Control": "no-store" } }),
      POST: ({ request }) => handleBreetWebhook(request),
    },
  },
});
