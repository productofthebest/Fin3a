import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";

describe("legacy currency swap RPC lockdown migration", () => {
  const migration = readFileSync(
    resolve(
      process.cwd(),
      "drizzle/migrations/0054_legacy_currency_swap_rpc_lockdown.sql",
    ),
    "utf8",
  );

  it("revokes direct execution from every Supabase API role", () => {
    expect(migration).toMatch(
      /REVOKE\s+ALL\s+PRIVILEGES\s+ON\s+FUNCTION\s+public\.execute_currency_swap\s*\(uuid,\s*text,\s*numeric,\s*text,\s*text\)\s+FROM\s+PUBLIC,\s*anon,\s*authenticated,\s*service_role\s*;/i,
    );
  });

  it("does not grant execution back or mutate financial history", () => {
    expect(migration).not.toMatch(
      /GRANT\s+EXECUTE\s+ON\s+FUNCTION\s+public\.execute_currency_swap/i,
    );
    expect(migration).not.toMatch(
      /\b(INSERT\s+INTO|UPDATE|DELETE\s+FROM|TRUNCATE)\s+public\.(account_ledger|currency_swaps)\b/i,
    );
  });
});
