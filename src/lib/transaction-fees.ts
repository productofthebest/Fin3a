import { BREET_STABLECOIN_NETWORKS } from "./breet-withdrawal-contract";
export const FEE_SERVICES = ["crypto_deposit", "crypto_withdrawal", "crypto_swap", "ngn_withdrawal", "ngn_deposit", "crypto_to_ngn", "crypto_to_usd", "ngn_to_usd", "usd_to_ngn", "ngn_to_ghs", "stablecoin_withdrawal"] as const;
export type FeeService = typeof FEE_SERVICES[number];
export interface FeeSetting { service: FeeService; id: string | null; rate_bps: number; high_rate_bps: number; threshold_usd: number; flat_ngn: number; created_at: string | null }
export const SERVICE_LABELS: Record<string, string> = { crypto_withdrawal: "Legacy USD withdrawals", crypto_swap: "Legacy swaps", ngn_withdrawal: "NGN bank withdrawals", ngn_deposit: "NGN bank top-ups", crypto_deposit: "Crypto deposits", crypto_to_ngn: "Crypto → NGN conversion", crypto_to_usd: "Crypto → USD conversion", ngn_to_usd: "NGN → USD conversion", usd_to_ngn: "USD → NGN conversion", ngn_to_ghs: "NGN → GHS conversion", stablecoin_withdrawal: "USDT/USDC withdrawals", bill_payment: "Bill commissions" };

/** Exact nonnegative decimal parsing; never silently round a provider quote. */
export function minorUnits(value: string, precision = 2): bigint {
  if (!Number.isInteger(precision) || precision < 0 || precision > 12 || !/^\d+(\.\d+)?$/.test(value)) throw new Error("Invalid monetary amount");
  const [whole = "0", fraction = ""] = value.split(".");
  if (fraction.length > precision) throw new Error("Unsupported amount precision");
  return BigInt(whole) * 10n ** BigInt(precision) + BigInt(fraction.padEnd(precision, "0") || "0");
}
export function decimalUnits(value: bigint, precision = 2): string {
  const sign = value < 0n ? "-" : "";
  const digits = (value < 0n ? -value : value).toString().padStart(precision + 1, "0");
  return precision === 0 ? sign + digits : `${sign}${digits.slice(0, -precision)}.${digits.slice(-precision)}`;
}
export function calculateFee(input: { service: string; asset?: string; currency: "NGN" | "USD"; payout: string; usdValue?: string; providerCharge?: string; networkCharge?: string; commissionIncluded?: boolean }, settings: readonly FeeSetting[]) {
  const payout = minorUnits(input.payout);
  if (payout <= 0n) throw new Error("Amount must be positive");
  let bps = 0;
  let fee = 0n;
  let version: string | null = null;
  if (input.service === "crypto_sell") throw new Error("Crypto selling is retired");
  const free = ["internal_transfer", "share_payment", "bill_split", "qr_payment", "bill_payment", "currency_swap"].includes(input.service);
  if (!free) {
    const config = settings.find(s => s.service === input.service);
    if (!config) throw new Error("Fee configuration unavailable");
    version = config.id;
    if (input.service === "ngn_withdrawal" || input.service === "ngn_deposit") {
      if (input.currency !== "NGN") throw new Error("NGN bank transfer required");
      fee = minorUnits(String(config.flat_ngn));
    } else {
      if (input.service !== "crypto_deposit" && input.asset !== "USDT" && input.asset !== "USDC") throw new Error("Unsupported crypto asset");
      if (!input.usdValue || minorUnits(input.usdValue) <= 0n) throw new Error("Verified USD valuation required");
      bps = minorUnits(input.usdValue) >= minorUnits(String(config.threshold_usd)) ? config.high_rate_bps : config.rate_bps;
      if (!Number.isInteger(bps) || bps < 0 || bps > 10000) throw new Error("Invalid fee rate");
      fee = (payout * BigInt(bps) + 5000n) / 10000n;
    }
  }
  if (input.commissionIncluded) fee = 0n; // trusted, verified agreement only; never a client input
  const provider = minorUnits(input.providerCharge ?? "0");
  const network = minorUnits(input.networkCharge ?? "0");
  const final = payout - fee - provider - network;
  if (final <= 0n) throw new Error("Charges leave no positive payout");
  return { feeVersionId: version, feeRateBps: bps, fin3aFee: decimalUnits(fee), providerCharge: decimalUnits(provider), networkCharge: decimalUnits(network), finalAmount: decimalUnits(final) };
}
/** Services that only exist in one currency; others (deposits, swaps, bills) can appear in both. */
const SINGLE_CURRENCY: Record<string, "NGN" | "USD"> = { ngn_withdrawal: "NGN", ngn_deposit: "NGN", crypto_withdrawal: "USD" };
export function servicesForCurrency(currency: string): [string, string][] {
  return Object.entries(SERVICE_LABELS).filter(([key]) => !SINGLE_CURRENCY[key] || SINGLE_CURRENCY[key] === currency);
}


export type Fin3aPricedService =
  | "ngn_to_usd" | "usd_to_ngn" | "ngn_to_ghs"
  | "stablecoin_withdrawal" | "ngn_withdrawal";

export type Fin3aFeeQuoteInput = {
  service: Fin3aPricedService;
  amount: string;
  currency: "NGN" | "USD";
  usdValue: string;
  /** Any crypto asset supported for Breet deposits (e.g. BTC, LTC, DOGE, BCH, USDT, USDC). */
  asset?: string;
  network?: string;
  /** Exact provider network fee from Breet's current supported-assets response. */
  providerCharge?: string;
  /** Current Breet integration setting returned by its account-details endpoint. */
  providerFeeBearer?: "user" | "business";
};

/** Customer-pays quote. Amount is the requested principal; provider and Fin3a
 * charges are added to the customer's debit and recorded separately. */
export function calculateCustomerPaysQuote(
  input: Fin3aFeeQuoteInput,
  settings: readonly FeeSetting[],
) {
  const principal = minorUnits(input.amount);
  const usdValue = minorUnits(input.usdValue);
  if (principal <= 0n || usdValue <= 0n) throw new Error("A positive amount and verified USD valuation are required");

  // The debit currency is part of the quote contract, not a display hint.
  // Reject mismatched pairs before calculating fees so a caller cannot apply
  // NGN pricing to a USD wallet (or vice versa).
  const requiredCurrency: Record<Fin3aPricedService, "NGN" | "USD"> = {
    ngn_to_usd: "NGN",
    usd_to_ngn: "USD",
    ngn_to_ghs: "NGN",
    stablecoin_withdrawal: "USD",
    ngn_withdrawal: "NGN",
  };
  if (input.currency !== requiredCurrency[input.service]) {
    throw new Error(`${input.service} requires a ${requiredCurrency[input.service]} debit account`);
  }

  const markupSetting = settings.find(setting => setting.service === input.service);
  if (!markupSetting) throw new Error("Fee configuration unavailable");
  const markupBps = input.service === "ngn_withdrawal" ? 0
    : usdValue >= minorUnits(String(markupSetting.threshold_usd))
      ? markupSetting.high_rate_bps : markupSetting.rate_bps;
  if (!Number.isInteger(markupBps) || markupBps < 0 || markupBps > 10000) {
    throw new Error("Invalid Fin3a markup configuration");
  }
  const fin3aMarkup = (principal * BigInt(markupBps) + 5000n) / 10000n;

  let providerFee = 0n;
  let providerFeeRateBps = 0;
  let networkFee = 0n;
  let providerFeeBearer: "user" | "business" | null = null;
  if (input.service === "stablecoin_withdrawal") {
    if (input.asset !== "USDT" && input.asset !== "USDC") throw new Error("Stablecoin withdrawal asset must be USDT or USDC");
    if (!input.network) throw new Error("Withdrawal network is required");
    const supportedNetworks = BREET_STABLECOIN_NETWORKS[input.asset];
    if (!supportedNetworks.includes(input.network as never)) {
      throw new Error("Network is not supported for the selected stablecoin");
    }
    if (input.providerCharge === undefined) {
      throw new Error("A current Breet network-fee quote is required before stablecoin withdrawal pricing");
    }
    if (input.providerFeeBearer !== "user" && input.providerFeeBearer !== "business") {
      throw new Error("A verified Breet withdrawal fee-bearer setting is required");
    }
    networkFee = minorUnits(input.providerCharge);
    if (networkFee < 0n || networkFee >= principal) {
      throw new Error("Breet network fee must be non-negative and lower than the requested payout");
    }
    providerFeeBearer = input.providerFeeBearer;
  } else if (input.service === "ngn_withdrawal") {
    if (input.currency !== "NGN") throw new Error("NGN bank withdrawal requires NGN");
    providerFee = minorUnits("50");
    if (input.providerCharge !== undefined && minorUnits(input.providerCharge) !== providerFee) {
      throw new Error("Flutterwave NGN withdrawal fee differs from the approved ₦50 policy");
    }
  }

  // Breet's "user" bearer deducts the network fee from the recipient payout;
  // "business" adds it to the provider debit, which Fin3a passes through to
  // the customer. Never assume one policy or a static network fee schedule.
  const customerNetworkCharge = providerFeeBearer === "business" ? networkFee : 0n;
  const customerDebit = principal + fin3aMarkup + providerFee + customerNetworkCharge;
  const recipientAmount = providerFeeBearer === "user" ? principal - networkFee : principal;
  return {
    service: input.service,
    currency: input.currency,
    principal: decimalUnits(principal),
    fin3aMarkup: decimalUnits(fin3aMarkup),
    fin3aMarkupRateBps: markupBps,
    providerFee: decimalUnits(providerFee),
    providerFeeRateBps,
    networkFee: decimalUnits(networkFee),
    customerDebit: decimalUnits(customerDebit),
    recipientAmount: decimalUnits(recipientAmount),
    feeBearer: providerFeeBearer ?? "user",
    feeVersionId: markupSetting.id,
  };
}

export type IncomingCryptoConversionQuoteInput = {
  /** Gross fiat value Breet would settle before its 0.5% conversion fee. */
  grossSettlement: string;
  currency: "NGN" | "USD";
  /** Independently verified USD valuation used to select the configured Fin3a markup tier. */
  usdValue: string;
  asset: string;
  providerCharge?: string;
};

/**
 * Incoming crypto is not a fiat-wallet debit: Breet deducts its 0.5% fee from
 * the conversion settlement. Fin3a's configured markup is also disclosed and
 * deducted from the gross fiat settlement, producing the customer's net wallet
 * credit. An exact providerCharge from a verified Breet quote takes precedence
 * over the local 0.5% estimate so the provider fee is never charged twice.
 */
export function calculateIncomingCryptoConversionQuote(
  input: IncomingCryptoConversionQuoteInput,
  settings: readonly FeeSetting[],
) {
  const gross = minorUnits(input.grossSettlement);
  const usdValue = minorUnits(input.usdValue);
  if (gross <= 0n || usdValue <= 0n) throw new Error("A positive settlement and verified USD valuation are required");
  if (!/^[A-Z0-9]{2,12}$/.test(input.asset)) throw new Error("A supported Breet crypto asset is required");

  const service = input.currency === "NGN" ? "crypto_to_ngn" : "crypto_to_usd";
  const markupSetting = settings.find(setting => setting.service === service);
  if (!markupSetting) throw new Error("Fin3a markup configuration unavailable");
  const markupBps = usdValue >= minorUnits(String(markupSetting.threshold_usd))
    ? markupSetting.high_rate_bps : markupSetting.rate_bps;
  if (!Number.isInteger(markupBps) || markupBps < 0 || markupBps > 10000) {
    throw new Error("Invalid Fin3a markup configuration");
  }

  const providerFee = input.providerCharge === undefined
    ? (gross * 50n + 5000n) / 10000n
    : minorUnits(input.providerCharge);
  const fin3aMarkup = (gross * BigInt(markupBps) + 5000n) / 10000n;
  const netCredit = gross - providerFee - fin3aMarkup;
  if (providerFee < 0n || netCredit <= 0n) throw new Error("Charges leave no positive customer credit");

  return {
    service,
    currency: input.currency,
    asset: input.asset,
    grossSettlement: decimalUnits(gross),
    providerFee: decimalUnits(providerFee),
    providerFeeRateBps: 50,
    fin3aMarkup: decimalUnits(fin3aMarkup),
    fin3aMarkupRateBps: markupBps,
    netCredit: decimalUnits(netCredit),
    feeBearer: "user" as const,
    feeVersionId: markupSetting.id,
  };
}
