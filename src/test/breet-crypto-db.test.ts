// @vitest-environment node
import { describe, expect, it } from "vitest";
import postgres from "postgres";

const databaseName = "fin3a_breet_test";
const testPort = 55441;

describe("isolated Breet crypto database invariants", () => {
  it.skipIf(!process.env["BREET_TEST_DATABASE"])(
    "persists one provider wallet, records verified address changes, and restricts RPC execution",
    async () => {
      const host = process.env["PGHOST"];
      const configuredDatabase = process.env["PGDATABASE"];
      const port = Number(process.env["PGPORT"]);
      if (process.env["BREET_TEST_DATABASE"] !== databaseName) {
        throw new Error(`Refusing database test: BREET_TEST_DATABASE must equal ${databaseName}`);
      }
      if (!host || !["127.0.0.1", "localhost"].includes(host)) {
        throw new Error("Refusing database test: PGHOST must be loopback");
      }
      if (configuredDatabase !== databaseName || port !== testPort) {
        throw new Error(`Refusing database test: expected ${databaseName} on 127.0.0.1:${testPort}`);
      }
      const db = postgres({
        host,
        port,
        database: databaseName,
        username: process.env["PGUSER"] ?? "postgres",
        password: process.env["PGPASSWORD"] ?? "",
        max: 1,
      });
      class RollbackFixture extends Error {}
      const userId = crypto.randomUUID();
      const adminId = crypto.randomUUID();
      const assetId = crypto.randomUUID();
      const testSymbol = `T${crypto.randomUUID().replaceAll("-", "").slice(0, 10)}`;
      const walletId = `breet-${crypto.randomUUID()}`;
      try {
        expect((await db`select current_database() as name, host(inet_server_addr()) as host`)[0]).toEqual({
          name: databaseName,
          host: "127.0.0.1",
        });
        const privileges = (await db`
          select
            has_function_privilege('authenticated','public.create_crypto_address(uuid,uuid,text,text)','execute') as authenticated_create,
            has_function_privilege('authenticated','public.sync_breet_crypto_address(uuid,uuid,text,text)','execute') as authenticated_sync,
            has_function_privilege('authenticated','public.admin_sync_breet_crypto_assets(jsonb)','execute') as authenticated_catalogue_sync,
            has_function_privilege('service_role','public.create_crypto_address(uuid,uuid,text,text)','execute') as service_create,
            has_function_privilege('service_role','public.sync_breet_crypto_address(uuid,uuid,text,text)','execute') as service_sync
        `)[0];
        expect(privileges).toEqual({
          authenticated_create: false,
          authenticated_sync: false,
          authenticated_catalogue_sync: true,
          service_create: true,
          service_sync: true,
        });

        await expect(db.begin(async (tx) => {
          // Replace only the role lookup in this disposable database transaction.
          // The real admin_require() function and its auth.uid() check remain under test.
          await tx.unsafe(`
            CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role)
            RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
              SELECT _user_id = '${adminId}'::uuid AND _role = 'admin'::public.app_role
            $$;
          `);
          await tx`
            insert into public.crypto_assets
              (id,symbol,name,network,min_deposit,active,provider_asset_id,provider_identifier,provider_is_active)
            values
              (${assetId},${testSymbol},'Test Token','Testnet',1,true,${`asset-${crypto.randomUUID()}`},${`identifier-${crypto.randomUUID()}`},true)
          `;

          const catalogue = [{
            id: `breet-asset-${crypto.randomUUID()}`,
            identifier: `TST-Testnet-${crypto.randomUUID()}`,
            name: "Breet Test Token",
            symbol: testSymbol,
            network: "Testnet",
            minimum: 2,
            isActive: true,
          }];
          await expect(tx.begin(async (adminTx) => {
            await adminTx`select set_config('request.jwt.claim.sub', ${userId}, true)`;
            await adminTx.unsafe("SET LOCAL ROLE authenticated");
            await adminTx`select public.admin_sync_breet_crypto_assets(${JSON.stringify(catalogue)}::jsonb)`;
            await adminTx.unsafe("RESET ROLE");
          })).rejects.toThrow(/forbidden/i);

          const synced = await tx.begin(async (adminTx) => {
            await adminTx`select set_config('request.jwt.claim.sub', ${adminId}, true)`;
            await adminTx.unsafe("SET LOCAL ROLE authenticated");
            const result = await adminTx`select public.admin_sync_breet_crypto_assets(${JSON.stringify(catalogue)}::jsonb) as changed`;
            await adminTx.unsafe("RESET ROLE");
            return result;
          });
          expect(Number(synced[0]?.["changed"])).toBe(1);
          const syncedAsset = await tx`
            select name,symbol,network,min_deposit,provider_asset_id,provider_identifier,provider_is_active
            from public.crypto_assets where provider_asset_id=${catalogue[0]!.id}
          `;
          expect(syncedAsset).toHaveLength(1);
          expect(syncedAsset[0]).toMatchObject({
            name: "Breet Test Token",
            symbol: testSymbol,
            network: "Testnet",
            min_deposit: "2",
            provider_identifier: catalogue[0]!.identifier,
            provider_is_active: true,
          });
          await expect(tx`select public.admin_sync_breet_crypto_assets('{"invalid":true}'::jsonb)`).rejects.toThrow(/Invalid Breet asset catalogue/);

          const create = async (address: string, providerWalletId: string) =>
            tx.begin(async (serviceTx) => {
              await serviceTx.unsafe("SET LOCAL ROLE service_role");
              const result = await serviceTx`
                select public.create_crypto_address(
                  ${userId}::uuid,${assetId}::uuid,${address},${providerWalletId}
                ) as result
              `;
              await serviceTx.unsafe("RESET ROLE");
              return result[0]?.["result"] as { status: string; address: string };
            });
          expect(await create("TtestAddress0001", walletId)).toMatchObject({ status: "created", address: "TtestAddress0001" });
          expect(await create("TtestAddress0001", walletId)).toMatchObject({ status: "existing", address: "TtestAddress0001" });
          await expect(create("TtestAddress0002", walletId)).rejects.toThrow(/replacement refused/);
          const sync = async (providerWalletId: string, address: string) =>
            tx.begin(async (serviceTx) => {
              await serviceTx.unsafe("SET LOCAL ROLE service_role");
              const result = await serviceTx`
                select public.sync_breet_crypto_address(
                  ${userId}::uuid,${assetId}::uuid,${providerWalletId},${address}
                ) as result
              `;
              await serviceTx.unsafe("RESET ROLE");
              return result[0]?.["result"] as { status: string; address: string };
            });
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
