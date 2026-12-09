import { createServerFn } from "@tanstack/react-start";
import { calculateCustomerPaysQuote, type FeeSetting } from "./transaction-fees";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { collectPages } from "./pagination";
import { accountCurrencies, selectCountryAccounts } from "./country-currency";
import {
  ACCOUNT_CURRENCIES,
  DEFAULT_NGN_PER_USD,
  computeAccountBalance,
  type AccountCurrency,
  type LedgerEntry,
} from "./accounts";

export const getAccountsOverview = createServerFn({ method: "GET" })
  .middleware([requireSupabaseAuth])
  .handler(async ({ context }) => {
    const { supabase, userId } = context;

    // Every user holds their local-currency account plus USD (idempotent per user+currency).
    const { data: prefs } = await supabase.from("user_settings").select("country").eq("user_id", userId).maybeSingle();
    const wanted = accountCurrencies(prefs?.country);
    for (const currency of wanted) {
      const { error } = await supabase
        .from("accounts")
        .upsert({ user_id: userId, currency }, { onConflict: "user_id,currency", ignoreDuplicates: true });
      if (error) throw new Error(error.message);
    }

    const [{ data: accounts, error: accErr }, { data: ledger }, { data: assets, error: assetErr }, { data: addresses, error: addrErr }, { data: fx, error: fxErr }] =
      await Promise.all([
        supabase.from("accounts").select("id, currency, created_at").eq("user_id", userId),
        collectPages((from, to) => supabase.from("account_ledger").select("id, account_id, kind, status, amount, currency, reference, created_at").eq("user_id", userId).order("created_at", { ascending: false }).order("id").range(from, to)).then(data => ({ data, error: null })),
        supabase.from("crypto_assets").select("id, symbol, name, network, min_deposit").eq("active", true).order("symbol"),
        supabase.from("crypto_addresses").select("id, asset_id, address, status").eq("user_id", userId),
        supabase.from("fx_settings").select("ngn_per_usd, updated_at").eq("id", true).maybeSingle(),
      ]);
    if (accErr) throw new Error(accErr.message);

    if (assetErr) throw new Error(assetErr.message);
    if (addrErr) throw new Error(addrErr.message);
    if (fxErr) throw new Error(fxErr.message);

    const entries = ledger ?? [];
    const accountCards = selectCountryAccounts(accounts ?? [], prefs?.country)
      .map((account) => {
      const own = entries.filter((e) => e.account_id === account.id);
      const balance = computeAccountBalance(own as LedgerEntry[]);
      return { ...account, balance, recent: own.slice(0, 5) };
    });

    return {
      accounts: accountCards,
      country: prefs?.country ?? "NG",
      cryptoAssets: (assets ?? []).map((asset) => ({
        ...asset,
        address: (addresses ?? []).find((a) => a.asset_id === asset.id) ?? null,
      })),
      fxRate: Number(fx?.ngn_per_usd ?? DEFAULT_NGN_PER_USD),
      fxUpdatedAt: fx?.updated_at ?? null,
      // A secret's presence is not evidence of an operational provider adapter.
      providerConnected: false,
    };
  });

/** Read-only NGN↔USD fee preview; it never authorizes a ledger movement. */
export const getCurrencySwapFeeQuote = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input: { fromCurrency: AccountCurrency; amount: string }) => {
    if (!ACCOUNT_CURRENCIES.includes(input.fromCurrency)) throw new Error("Unsupported currency");
    if (!/^\d+(\.\d{1,2})?$/.test(input.amount)) throw new Error("Enter a valid amount");
    const amount = Number(input.amount);
    if (!Number.isFinite(amount) || amount <= 0 || amount > 1_000_000_000) throw new Error("Enter a valid amount");
    return input;
  })
  .handler(async ({ data, context }) => {
    const { data: fx, error: fxError } = await context.supabase.from("fx_settings").select("ngn_per_usd, updated_at").eq("id", true).maybeSingle();
    if (fxError) throw new Error("Swap quote is unavailable.");
    const rate = Number(fx?.ngn_per_usd);
    if (!Number.isFinite(rate) || rate <= 0) throw new Error("A configured NGN/USD rate is unavailable.");
    const { data: schedule, error: feeError } = await context.supabase.rpc("current_fee_schedule");
    if (feeError || !Array.isArray(schedule)) throw new Error("Swap fee configuration is unavailable.");
    const service = data.fromCurrency === "NGN" ? "ngn_to_usd" : "usd_to_ngn";
    const setting = schedule.find((item: { service?: string }) => item.service === service) as FeeSetting | undefined;
    if (!setting) throw new Error("Swap fee configuration is unavailable.");
    const amount = Number(data.amount);
    const usdValue = data.fromCurrency === "USD" ? data.amount : (amount / rate).toFixed(2);
    const feeQuote = calculateCustomerPaysQuote({ service, amount: data.amount, currency: data.fromCurrency, usdValue }, [setting]);
    const destinationAmount = data.fromCurrency === "NGN" ? Math.round((amount / rate) * 100) / 100 : Math.round((amount * rate) * 100) / 100;
    if (!Number.isFinite(destinationAmount) || destinationAmount <= 0) throw new Error("Amount is too small to convert.");
    return { available: false as const, indicativeOnly: true as const, reason: "provider_quote_and_fee_snapshot_not_yet_supported", fromCurrency: data.fromCurrency, toCurrency: data.fromCurrency === "NGN" ? "USD" : "NGN", sourceAmount: data.amount, sourceFee: feeQuote.fin3aMarkup, totalSourceDebit: feeQuote.customerDebit, destinationAmount: destinationAmount.toFixed(2), rate: rate.toString(), rateUpdatedAt: fx?.updated_at ?? null, feeVersionId: feeQuote.feeVersionId, feeRateBps: feeQuote.fin3aMarkupRateBps };
  });

/** Legacy direct swap is blocked until quote-bound fee snapshots and atomic dual-ledger posting exist. */
export const executeSwap = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input: { fromCurrency: AccountCurrency; amount: number }) => input)
  .handler(async () => {
    throw new Error("Currency swaps are temporarily unavailable while fee-bound quote confirmation is being implemented.");
  });

