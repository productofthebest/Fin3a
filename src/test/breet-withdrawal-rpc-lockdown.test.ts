import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";

describe("Breet withdrawal RPC safety lockdown", () => {
  const migration = readFileSync(
    resolve(process.cwd(), "drizzle/migrations/0057_breet_withdrawal_rpc_lockdown.sql"),
    "utf8",
  );

  it("revokes API and service-role execution from unverified reserve and finalization RPCs", () => {
    expect(migration).toMatch(/REVOKE ALL ON FUNCTION public\.reserve_breet_withdrawal\([\s\S]*?FROM PUBLIC, anon, authenticated, service_role/i);
    expect(migration).toMatch(/REVOKE ALL ON FUNCTION public\.mark_breet_withdrawal_submission\([\s\S]*?FROM PUBLIC, anon, authenticated, service_role/i);
    expect(migration).toMatch(/REVOKE ALL ON FUNCTION public\.apply_breet_withdrawal_evidence\([\s\S]*?FROM PUBLIC, anon, authenticated, service_role/i);
  });
});
