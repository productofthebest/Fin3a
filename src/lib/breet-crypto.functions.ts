import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";

const assetSchema = z.object({
  id: z.string().min(1).max(120),
  identifier: z.string().min(1).max(120),
  name: z.string().min(1).max(120),
  symbol: z.string().min(1).max(20),
  network: z.string().min(1).max(80),
  minimum: z.coerce.number().finite().nonnegative(),
  // Breet's published OpenAPI example does not include isActive.
  // An asset present in the supported-assets response is available unless explicitly disabled.
  isActive: z.boolean().optional().default(true),
  icon: z.string().url().max(2048).optional(),
  txLink: z.string().url().max(2048).optional(),
  flagFeeUSD: z.coerce.number().finite().nonnegative().optional(),
  type: z.string().max(40).optional(),
  isAccountBased: z.boolean().optional(),
  confirmations: z.number().int().nonnegative().optional(),
  rate: z.record(z.string(), z.number().finite()).optional(),
});

type BreetAsset = z.infer<typeof assetSchema>;

// Verified against Breet's published Fetch Wallet By ID response example.
// The API envelope is unwrapped by breetRequest; these are the required data fields.
const breetWalletSchema = z.object({
  id: z.string().min(8).max(120),
  address: z.string().min(8).max(200),
  identifier: z.string().min(1).max(120),
  asset: z.string().min(1).max(120),
  isActive: z.boolean(),
});
type CryptoAsset = {
  id: string;
  symbol: string;
  name: string;
  network: string;
  min_deposit: number | null;
  active: boolean;
  provider_asset_id: string | null;
  provider_identifier: string | null;
  provider_is_active: boolean;
};

class BreetRequestError extends Error {
  constructor(readonly status: number) {
    super("Breet request failed.");
    this.name = "BreetRequestError";
  }
}

function breetConfig() {
  const appId = process.env["BREET_APP_ID"];
  const appSecret = process.env["BREET_APP_SECRET"];
  const environment = process.env["BREET_ENV"] === "production" ? "production" : "sandbox";
  return { appId, appSecret, environment, configured: Boolean(appId && appSecret) };
}

async function breetRequest(path: string, init?: RequestInit) {
  const config = breetConfig();
  if (!config.configured) throw new Error("Breet is not configured. Add BREET_APP_ID and BREET_APP_SECRET to server secrets first.");
  const response = await fetch(`https://api.breet.io/v1${path}`, {
    ...init,
    cache: "no-store",
    redirect: "error",
    signal: AbortSignal.timeout(15_000),
    headers: {
      "x-app-id": config.appId!,
      "x-app-secret": config.appSecret!,
      "X-Breet-Env": config.environment,
      ...(init?.body ? { "Content-Type": "application/json" } : {}),
      ...(init?.headers ?? {}),
    },
  });
  const body = await response.json().catch(() => null) as { success?: boolean; message?: string; data?: unknown } | null;
  if (!response.ok || body?.success !== true) throw new BreetRequestError(response.status);
  return body.data;
}

async function requireAdmin(supabase: any, userId: string) {
  const { data, error } = await supabase.rpc("has_role", { _user_id: userId, _role: "admin" });
  if (error || data !== true) throw new Error("Administrator access required.");
}

export const getAdminCryptoAssets = createServerFn({ method: "GET" })
  .middleware([requireSupabaseAuth])
  .handler(async ({ context }) => {
    await requireAdmin(context.supabase, context.userId);
    const { data, error } = await (context.supabase as any).from("crypto_assets").select("*").order("symbol").order("network");
    if (error) throw new Error("Could not load crypto assets.");
    const { data: addressHistory, error: historyError } = await (context.supabase as any)
      .from("crypto_address_history")
      .select("id, user_id, asset_id, provider_wallet_id, address, replaced_at")
      .order("replaced_at", { ascending: false })
      .limit(50);
    if (historyError) throw new Error("Could not load Breet address history.");
    return {
      assets: (data ?? []) as CryptoAsset[],
      addressHistory: addressHistory ?? [],
      providerConfigured: breetConfig().configured,
      environment: breetConfig().environment,
    };
  });

export const syncBreetCryptoAssets = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .handler(async ({ context }) => {
    await requireAdmin(context.supabase, context.userId);
    const raw = await breetRequest("/trades/assets");
    const parsed = z.array(assetSchema).max(100).safeParse(raw);
    if (!parsed.success) throw new Error("Breet returned an unsupported asset catalogue.");
    const assets: BreetAsset[] = parsed.data;
    const { data, error } = await (context.supabase as any).rpc("admin_sync_breet_crypto_assets", { _assets: assets });
    if (error) throw new Error("Could not save the Breet asset catalogue.");
    return { synced: Number(data ?? 0) };
  });

export const setCryptoAssetEnabled = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input) => z.object({ assetId: z.string().uuid(), active: z.boolean() }).parse(input))
  .handler(async ({ data, context }) => {
    await requireAdmin(context.supabase, context.userId);
    const { error } = await (context.supabase as any).rpc("admin_set_crypto_asset_active", {
      _asset_id: data.assetId,
      _active: data.active,
    });
    if (error) throw new Error(error.message.includes("unavailable") ? "Breet currently marks this asset as unavailable." : "Could not update the crypto asset.");
    return { ok: true };
  });

export const reconcileMyCryptoAddresses = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .handler(async ({ context }) => {
    const { data: addresses, error } = await (context.supabase as any).from("crypto_addresses")
      .select("id, asset_id, address, provider_wallet_id, status")
      .eq("user_id", context.userId)
      .eq("status", "active")
      .limit(30);
    if (error) throw new Error("Could not load your crypto addresses for verification.");

    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    let updated = 0;
    let unchanged = 0;
    let needsReview = 0;
    for (const address of addresses ?? []) {
      if (!address.provider_wallet_id) { needsReview += 1; continue; }
      try {
        const { data: expectedAsset, error: expectedAssetError } = await (context.supabase as any)
          .from("crypto_assets")
          .select("provider_asset_id, provider_identifier")
          .eq("id", address.asset_id)
          .maybeSingle();
        if (expectedAssetError || !expectedAsset?.provider_asset_id || !expectedAsset.provider_identifier) {
          needsReview += 1;
          continue;
        }
        const rawWallet = await breetRequest("/trades/wallets/" + encodeURIComponent(address.provider_wallet_id));
        const providerWallet = breetWalletSchema.safeParse(rawWallet);
        if (!providerWallet.success
          || providerWallet.data.id !== address.provider_wallet_id
          || providerWallet.data.asset !== expectedAsset.provider_asset_id
          || providerWallet.data.identifier !== expectedAsset.provider_identifier
          || providerWallet.data.isActive !== true) {
          needsReview += 1;
          continue;
        }
        const { data: result, error: syncError } = await (supabaseAdmin as any).rpc("sync_breet_crypto_address", {
          _user_id: context.userId,
          _asset_id: address.asset_id,
          _provider_wallet_id: providerWallet.data.id,
          _verified_address: providerWallet.data.address,
        });
        if (syncError || !result?.address) { needsReview += 1; continue; }
        if (result.status === "updated") updated += 1;
        else unchanged += 1;
      } catch {
        // Provider failure never replaces or hides the last verified address.
        needsReview += 1;
      }
    }
    return { checked: (addresses ?? []).length, updated, unchanged, needsReview };
  });

export const generateCryptoAddress = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input) => z.object({ assetId: z.string().uuid() }).parse(input))
  .handler(async ({ data, context }) => {
    const { supabase, userId } = context;
    const { data: asset, error: assetError } = await (supabase as any).from("crypto_assets")
      .select("id, provider_asset_id, active, provider_is_active")
      .eq("id", data.assetId)
      .maybeSingle();
    if (assetError || !asset || !asset.active || !asset.provider_is_active || !asset.provider_asset_id) {
      throw new Error("This crypto asset is not currently available.");
    }

    const { data: existing, error: addressError } = await (supabase as any).from("crypto_addresses")
      .select("id, address, status, provider_wallet_id")
      .eq("user_id", userId)
      .eq("asset_id", data.assetId)
      .maybeSingle();
    if (addressError) throw new Error("Could not check your existing crypto address.");
    if (existing?.status === "active" && (!existing.provider_wallet_id || !existing.address)) {
      throw new Error("Your existing crypto address needs administrator reconciliation. Fin3a will not generate a second wallet.");
    }
    if (existing?.status === "active" && existing.address && existing.provider_wallet_id) {
      // Reconcile only against Breet's authenticated Fetch Wallet By ID endpoint.
      // If Breet is unavailable or its identity does not match, retain the last
      // verified Fin3a address and fail closed; never generate a replacement wallet.
      const rawWallet = await breetRequest(`/trades/wallets/${encodeURIComponent(existing.provider_wallet_id)}`);
      const providerWallet = breetWalletSchema.safeParse(rawWallet);
      if (!providerWallet.success
        || providerWallet.data.id !== existing.provider_wallet_id
        || providerWallet.data.asset !== asset.provider_asset_id
        || providerWallet.data.isActive !== true) {
        throw new Error("Breet wallet verification could not be confirmed. Your last verified deposit address is unchanged.");
      }
      const { data: mappedAsset } = await (supabase as any).from("crypto_assets")
        .select("provider_identifier").eq("id", data.assetId).maybeSingle();
      if (!mappedAsset?.provider_identifier || providerWallet.data.identifier !== mappedAsset.provider_identifier) {
        throw new Error("Breet wallet asset does not match this Fin3a wallet. Your existing address is unchanged.");
      }
      const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
      const { data: synced, error: syncError } = await (supabaseAdmin as any).rpc("sync_breet_crypto_address", {
        _user_id: userId,
        _asset_id: data.assetId,
        _provider_wallet_id: providerWallet.data.id,
        _verified_address: providerWallet.data.address,
      });
      if (syncError || !synced?.address) {
        throw new Error("Breet address reconciliation failed. Your last verified deposit address is unchanged.");
      }
      return { address: String(synced.address) };
    }

    let raw: unknown;
    try {
      raw = await breetRequest(`/trades/sell/assets/${encodeURIComponent(asset.provider_asset_id)}/generate-address`, {
        method: "POST",
        body: JSON.stringify({ label: userId }),
      });
    } catch (error) {
      // Breet rejects a repeated label with HTTP 400. Do not blindly retry: the
      // first request may have succeeded remotely even if Fin3a did not receive it.
      if (error instanceof BreetRequestError && error.status === 400) {
        throw new Error("Breet reports that a wallet with this user label may already exist. Refresh your crypto wallet or contact support before trying again.");
      }
      throw new Error("Could not generate a Breet wallet address. Please try again later.");
    }

    const wallet = z.object({ id: z.string().min(8).max(120), address: z.string().min(8).max(200) }).safeParse(raw);
    if (!wallet.success) throw new Error("Breet did not return a valid wallet address.");

    // Persist only through the service-role-only RPC after Breet has returned a real address.
    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const { data: saved, error: saveError } = await (supabaseAdmin as any).rpc("create_crypto_address", {
      _user_id: userId,
      _asset_id: data.assetId,
      _address: wallet.data.address,
      _provider_wallet_id: wallet.data.id,
    });
    if (saveError || !saved?.address) throw new Error("Breet created the address, but Fin3a could not save it. Contact support before generating another.");
    return { address: String(saved.address) };
  });
