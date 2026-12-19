import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";

describe("persisted indicative NGN/USD quote migration", () => {
  const migration = readFileSync(
    resolve(process.cwd(), "drizzle/migrations/0055_persisted_indicative_currency_swap_quotes.sql"),
    "utf8",
  );

  it("persists expiring, user-owned quote evidence with customer-pays amounts", () => {
    expect(migration).toMatch(/CREATE TABLE public\.currency_swap_quotes/i);
    expect(migration).toMatch(/UNIQUE\s*\(user_id,\s*idempotency_key\)/i);
    expect(migration).toMatch(/customer_debit\s*=\s*source_amount\s*\+\s*fin3a_markup/i);
    expect(migration).toMatch(/expires_at\s+timestamptz\s+NOT NULL/i);
    expect(migration).toMatch(/rate_source\s*=\s*'owner_managed_indicative'/i);
    expect(migration).toMatch(/rate_state\s*=\s*'indicative'/i);
  });

  it("serializes duplicate quote requests and makes quote evidence immutable", () => {
    expect(migration).toMatch(/pg_advisory_xact_lock\(hashtextextended\(uid::text/i);
    expect(migration).toMatch(/BEFORE UPDATE OR DELETE ON public\.currency_swap_quotes/i);
    expect(migration).toMatch(/GRANT EXECUTE ON FUNCTION public\.create_indicative_currency_swap_quote\(text,numeric,uuid\) TO authenticated/i);
  });

  it("does not post wallet ledger entries or expose a confirmation path", () => {
    expect(migration).not.toMatch(/INSERT\s+INTO\s+public\.account_ledger/i);
    expect(migration).not.toMatch(/CREATE\s+(OR REPLACE\s+)?FUNCTION\s+public\.confirm_currency_swap/i);
    expect(migration).not.toMatch(/GRANT EXECUTE ON FUNCTION public\.execute_currency_swap/i);
  });
  it("uses the persisted eight-decimal FX rate for quote arithmetic", () => {
    const precisionMigration = readFileSync(
      resolve(process.cwd(), "drizzle/migrations/0056_currency_swap_quote_rate_precision.sql"),
      "utf8",
    );
    expect(precisionMigration).toMatch(/effective_rate\s+numeric\(30,8\)/i);
    expect(precisionMigration).toMatch(/effective_rate\s*:=\s*round\(fx\.ngn_per_usd,\s*8\)/i);
    expect(precisionMigration).toMatch(/source_amount\s*\/\s*effective_rate/i);
    expect(precisionMigration).toMatch(/source_amount\s*\*\s*effective_rate/i);
    expect(precisionMigration).toMatch(/\n\s*effective_rate,\s*'owner_managed_indicative'/i);
  });

});
