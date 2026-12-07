import { randomUUID } from "node:crypto";
import { createFileRoute } from "@tanstack/react-router";
import { verifyBearer, jsonError } from "@/lib/api-auth.server";
import { encryptVendorBankAccount } from "@/lib/ngn-vendor-bank-encryption.server";
import { listNigerianBanks, resolveBankAccount } from "@/lib/flutterwave.server";

// Creates a verified NGN vendor beneficiary. The full account number is
// encrypted server-side and is never returned to the browser.
export const Route = createFileRoute("/api/split-bill/vendor-beneficiary")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const auth = await verifyBearer(request);
        if ("error" in auth) return auth.error;

        const body: unknown = await request.json().catch(() => null);
        if (!body || typeof body !== "object") return jsonError(400, "Invalid beneficiary details.");
        const input = body as Record<string, unknown>;
        const billId = typeof input["billId"] === "string" ? input["billId"] : "";
        const bankCode = typeof input["bankCode"] === "string" ? input["bankCode"].trim() : "";
        const accountNumber = typeof input["accountNumber"] === "string" ? input["accountNumber"].trim() : "";
        if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(billId)
          || !/^[A-Za-z0-9_-]{1,32}$/.test(bankCode)
          || !/^[0-9]{10}$/.test(accountNumber)) {
          return jsonError(400, "Enter a valid Nigerian bank and 10-digit account number.");
        }

        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        const { data: bill, error: billError } = await supabaseAdmin
          .from("split_bills")
          .select("id, creator_id, currency, status, settlement_mode, settlement_status")
          .eq("id", billId)
          .maybeSingle();
        if (billError || !bill) return jsonError(404, "Vendor Split Bill not found.");
        if (bill.creator_id !== auth.userId) return jsonError(403, "Only the bill creator can add the vendor bank account.");
        if (bill.settlement_mode !== "ngn_vendor" || bill.currency !== "NGN" || bill.status !== "open"
          || !["awaiting_acceptance", "awaiting_payment"].includes(bill.settlement_status ?? "")) {
          return jsonError(409, "This bill cannot accept beneficiary changes.");
        }

        const { data: existing, error: existingError } = await supabaseAdmin
          .from("split_bill_vendor_beneficiaries")
          .select("id")
          .eq("bill_id", billId)
          .maybeSingle();
        if (existingError) return jsonError(503, "Beneficiary details are temporarily unavailable.");
        if (existing) return jsonError(409, "A vendor bank account is already registered for this bill.");

        try {
          const banks = await listNigerianBanks();
          const bank = banks.find(item => item.code === bankCode);
          if (!bank) return jsonError(400, "Select a valid Nigerian bank.");
          const resolved = await resolveBankAccount(accountNumber, bankCode);
          if (resolved.accountNumber !== accountNumber || !resolved.accountName.trim()) {
            return jsonError(422, "The bank account could not be verified.");
          }

          const beneficiaryId = randomUUID();
          const encrypted = encryptVendorBankAccount(accountNumber, beneficiaryId);
          const { error: beneficiaryError } = await supabaseAdmin
            .from("split_bill_vendor_beneficiaries")
            .insert({
              id: beneficiaryId,
              bill_id: billId,
              created_by: auth.userId,
              country_code: "NG",
              currency: "NGN",
              bank_code: bankCode,
              bank_name: bank.name,
              account_name: resolved.accountName.trim(),
              account_number_last4: accountNumber.slice(-4),
              verification_status: "verified",
              verified_at: new Date().toISOString(),
            });
          if (beneficiaryError) return jsonError(503, "The verified beneficiary could not be saved.");

          const { error: secretError } = await supabaseAdmin
            .from("split_bill_vendor_bank_secrets")
            .insert({
              beneficiary_id: beneficiaryId,
              account_number_ciphertext: `\\x${encrypted.ciphertext.toString("hex")}`,
              encryption_key_version: encrypted.keyVersion,
            });
          if (secretError) {
            await supabaseAdmin.from("split_bill_vendor_beneficiaries").delete().eq("id", beneficiaryId);
            console.error("vendor beneficiary secret persistence failed");
            return jsonError(503, "The verified beneficiary could not be secured.");
          }

          return Response.json({
            beneficiary: {
              id: beneficiaryId,
              bankName: bank.name,
              accountName: resolved.accountName.trim(),
              accountNumberLast4: accountNumber.slice(-4),
              verificationStatus: "verified",
            },
          }, { headers: { "Cache-Control": "no-store" } });
        } catch {
          // Never return provider messages or account details to the client.
          return jsonError(503, "Bank account verification is temporarily unavailable.");
        }
      },
    },
  },
});
