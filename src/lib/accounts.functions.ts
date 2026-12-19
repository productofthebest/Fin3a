import { createServerFn } from "@tanstack/react-start";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { collectPages } from "./pagination";
import { isValidFiatAmountInput } from "./fiat-amount";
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
    const [whole] = input.amount.split(".");
    if (whole.length > 10 || /^0+(?:\.0{1,2})?$/.test(input.amount)) throw new Error("Enter a valid amount");
    if (input.fromCurrency !== "NGN" && input.fromCurrency !== "USD") throw new Error("Unsupported currency");
    return input;
  })
  .handler(async ({ data, context }) => {
    const { data: quote, error } = await context.supabase.rpc("create_indicative_currency_swap_quote", {
      _from_currency: data.fromCurrency,
      _amount: data.amount,
      _idempotency_key: crypto.randomUUID(),
    });
    if (error) throw new Error("Swap quote is unavailable.");
    const result = quote as {
      status?: string;
      quote_id?: string;
      from_currency?: AccountCurrency;
      to_currency?: AccountCurrency;
      source_amount?: string | number;
      destination_amount?: string | number;
      fin3a_markup?: string | number;
      customer_debit?: string | number;
      rate?: string | number;
      rate_source?: string;
      rate_state?: string;
      fee_version_id?: string | null;
      fee_rate_bps?: number;
      expires_at?: string;
      rate_updated_at?: string | null;
    };
    if (result.status !== "quoted" || !result.quote_id) {
      const messages: Record<string, string> = {
        account_not_found: "Your source wallet is unavailable.",
        rate_unavailable: "The indicative exchange rate is unavailable.",
        fee_unavailable: "Swap fee configuration is unavailable.",
        amount_too_small: "The amount is too small to convert.",
        idempotency_conflict: "This quote request conflicts with an earlier request.",
        expired: "This quote has expired. Request a new quote.",
      };
      throw new Error(messages[result.status ?? ""] ?? "Swap quote is unavailable.");
    }
    return {
      available: false as const,
      indicativeOnly: true as const,
      reason: "verified_executable_fx_source_and_quote_confirmation_not_yet_supported",
      quoteId: result.quote_id,
      fromCurrency: result.from_currency,
      toCurrency: result.to_currency,
      sourceAmount: String(result.source_amount),
      principal: String(result.source_amount),
      fin3aMarkup: String(result.fin3a_markup),
      providerFee: "0.00",
      totalSourceDebit: String(result.customer_debit),
      destinationAmount: String(result.destination_amount),
      recipientAmount: String(result.destination_amount),
      rate: String(result.rate),
      rateSource: result.rate_source,
      rateState: result.rate_state,
      rateUpdatedAt: result.rate_updated_at ?? null,
      feeVersionId: result.fee_version_id ?? null,
      feeRateBps: result.fee_rate_bps ?? 0,
      expiresAt: result.expires_at,
    };
  });

/** Legacy direct swap is blocked until quote-bound fee snapshots and atomic dual-ledger posting exist. */
export const executeSwap = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input: { fromCurrency: AccountCurrency; amount: number }) => input)
  .handler(async () => {
    throw new Error("Currency swaps are temporarily unavailable while fee-bound quote confirmation is being implemented.");
  });

