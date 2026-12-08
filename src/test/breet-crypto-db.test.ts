// @vitest-environment node
import { describe, expect, it } from "vitest";
import postgres from "postgres";

describe("isolated Breet crypto database invariants", () => {
  it.skipIf(!process.env["PGHOST"] || !process.env["SUPABASE_URL"])(
    "persists one provider wallet, records verified address changes, and restricts RPC execution",
    async () => {
      const host = process.env["PGHOST"];
      const backend = new URL(process.env["SUPABASE_URL"] ?? "https://invalid.example");
      expect(["127.0.0.1", "localhost", "::1"]).toContain(host);
      expect(["127.0.0.1", "localhost", "::1"]).toContain(backend.hostname);
      if (!host) throw new Error("Isolated PostgreSQL host unavailable");
      const db = postgres({
        host,
        port: Number(process.env["PGPORT"] ?? 5432),
        database: process.env["PGDATABASE"] ?? "postgres",
        username: process.env["PGUSER"] ?? "postgres",
        password: process.env["PGPASSWORD"] ?? "",
        max: 1,
      });
      class RollbackFixture extends Error {}
      const userId = crypto.randomUUID();
      const assetId = crypto.randomUUID();
      const walletId = `breet-${crypto.randomUUID()}`;
      try {
        expect((await db`select host(inet_server_addr()) as host`)[0]?.["host"]).toBe("127.0.0.1");
        const privileges = (await db`
          select
            has_function_privilege('authenticated','public.create_crypto_address(uuid,uuid,text,text)','execute') as authenticated_create,
            has_function_privilege('authenticated','public.sync_breet_crypto_address(uuid,uuid,text,text)','execute') as authenticated_sync,
            has_function_privilege('service_role','public.create_crypto_address(uuid,uuid,text,text)','execute') as service_create,
            has_function_privilege('service_role','public.sync_breet_crypto_address(uuid,uuid,text,text)','execute') as service_sync
        `)[0];
        expect(privileges).toEqual({
          authenticated_create: false,
          authenticated_sync: false,
          service_create: true,
          service_sync: true,
        });

        await expect(db.begin(async (tx) => {
          await tx`
            insert into public.crypto_assets
              (id,symbol,name,network,min_deposit,active,provider_asset_id,provider_identifier,provider_is_active)
            values
              (${assetId},'TST','Test Token','Testnet',1,true,${`asset-${crypto.randomUUID()}`},${`identifier-${crypto.randomUUID()}`},true)
          `;
          const create = async (address: string, providerWalletId: string) =>
            (await tx`
              select public.create_crypto_address(
                ${userId}::uuid,${assetId}::uuid,${address},${providerWalletId}
              ) as result
            `)[0]?.["result"] as { status: string; address: string };
          expect(await create("TtestAddress0001", walletId)).toMatchObject({ status: "created", address: "TtestAddress0001" });
          expect(await create("TtestAddress0001", walletId)).toMatchObject({ status: "existing", address: "TtestAddress0001" });
          await expect(create("TtestAddress0002", walletId)).rejects.toThrow(/replacement refused/);
          const sync = async (providerWalletId: string, address: string) =>
            (await tx`
              select public.sync_breet_crypto_address(
                ${userId}::uuid,${assetId}::uuid,${providerWalletId},${address}
              ) as result
            `)[0]?.["result"] as { status: string; address: string };
          expect(await sync(walletId, "TtestAddress0001")).toMatchObject({ status: "unchanged" });
          expect(await sync(walletId, "TtestAddress0002")).toMatchObject({ status: "updated", address: "TtestAddress0002" });
          await expect(sync(`breet-${crypto.randomUUID()}`, "TtestAddress0003")).rejects.toThrow(/identity mismatch/);
          const history = await tx`
            select user_id,asset_id,provider_wallet_id,address
            from public.crypto_address_history where user_id=${userId}::uuid and asset_id=${assetId}::uuid
          `;
          expect(history).toHaveLength(1);
          expect(history[0]).toMatchObject({ user_id: userId, asset_id: assetId, provider_wallet_id: walletId, address: "TtestAddress0001" });
          await expect(tx`update public.crypto_address_history set address='tampered' where user_id=${userId}::uuid`).rejects.toThrow(/immutable/);
          throw new RollbackFixture("rollback isolated Breet test fixture");
        })).rejects.toBeInstanceOf(RollbackFixture);
      } finally {
        await db.end();
      }
    },
  );
});
