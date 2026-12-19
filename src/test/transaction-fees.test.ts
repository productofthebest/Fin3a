import { describe, expect, it } from "vitest";
import { calculateFee, calculateCustomerPaysQuote, calculateIncomingCryptoConversionQuote, servicesForCurrency, minorUnits, type FeeSetting } from "../lib/transaction-fees";
import { summarizeRevenue } from "../lib/revenue-report";
const settings: FeeSetting[] = ["crypto_deposit","crypto_withdrawal","crypto_swap","ngn_withdrawal","ngn_deposit"].map(service => ({ service: service as FeeSetting["service"], id:null,rate_bps:service === "crypto_swap" ? 10 : (service === "ngn_withdrawal" || service === "ngn_deposit") ? 0 : 100, high_rate_bps:service === "crypto_swap" ? 10 : (service === "ngn_withdrawal" || service === "ngn_deposit") ? 0 : 50, threshold_usd:5000,flat_ngn:(service === "ngn_withdrawal" || service === "ngn_deposit") ? 50 : 0,created_at:null }));
describe("Launch fee rules", () => {
  for (const service of ["crypto_deposit","crypto_withdrawal"]) for (const asset of ["USDT","USDC"]) for (const [value, fee] of ([["999.99","10.00"],["1000","10.00"],["4999.99","50.00"],["5000","25.00"],["10000","50.00"]] as const)) it(`${service} ${asset} USD ${value}`, () => expect(calculateFee({service,asset,currency:"USD",payout:value,usdValue:value},settings).fin3aFee).toBe(fee));
  for (const currency of ["NGN","USD"] as const) it(`BTC deposit to ${currency} charges 1% under USD 5,000`, () => expect(calculateFee({service:"crypto_deposit",asset:"BTC",currency,payout:"1000",usdValue:"1000"},settings).fin3aFee).toBe("10.00"));
  it("rejects retired crypto selling", () => expect(() => calculateFee({service:"crypto_sell",asset:"USDT",currency:"USD",payout:"100",usdValue:"100"},settings)).toThrow());
  for (const service of ["internal_transfer","share_payment","bill_split","qr_payment","bill_payment","currency_swap"]) it(`free ${service}`, () => expect(calculateFee({service,currency:"NGN",payout:"5000"},settings).finalAmount).toBe("5000.00"));
  it("deducts flat NGN 50 from bank top-up", () => expect(calculateFee({service:"ngn_deposit",currency:"NGN",payout:"5000"},settings)).toMatchObject({fin3aFee:"50.00",finalAmount:"4950.00"}));
  it("rejects USD bank top-up", () => expect(() => calculateFee({service:"ngn_deposit",currency:"USD",payout:"5000"},settings)).toThrow());
  it("deducts flat NGN 50 from payout", () => expect(calculateFee({service:"ngn_withdrawal",currency:"NGN",payout:"5000"},settings)).toMatchObject({fin3aFee:"50.00",finalAmount:"4950.00"}));
  it("keeps provider charges separate", () => expect(calculateFee({service:"ngn_withdrawal",currency:"NGN",payout:"5000",providerCharge:"20",networkCharge:"5"},settings).finalAmount).toBe("4925.00"));
  it("rejects no positive payout", () => expect(() => calculateFee({service:"ngn_withdrawal",currency:"NGN",payout:"50"},settings)).toThrow());
  it("rejects BTC withdrawal", () => expect(() => calculateFee({service:"crypto_withdrawal",asset:"BTC",currency:"USD",payout:"100",usdValue:"100"},settings)).toThrow());
  it("crypto swaps charge 0.1%", () => expect(calculateFee({service:"crypto_swap",asset:"USDT",currency:"USD",payout:"5000",usdValue:"5000"},settings).fin3aFee).toBe("5.00"));
  it("keeps the 0.1% swap fee below the withdrawal threshold", () => expect(calculateFee({service:"crypto_swap",asset:"USDC",currency:"USD",payout:"1000",usdValue:"1000"},settings)).toMatchObject({feeRateBps:10,fin3aFee:"1.00",finalAmount:"999.00"}));
  it("does not charge included commission twice", () => expect(calculateFee({service:"crypto_deposit",asset:"USDT",currency:"USD",payout:"5000",usdValue:"5000",commissionIncluded:true},settings).fin3aFee).toBe("0.00"));
  it("rejects imprecise quotes", () => expect(() => minorUnits("1.001")).toThrow());
  it("requires verified tier valuation", () => expect(() => calculateFee({service:"crypto_deposit",asset:"USDT",currency:"USD",payout:"100"},settings)).toThrow());
});
it("separates currency, estimates, settlement and refund from earned revenue", () => {
  const quotes = [{id:"a",service:"crypto_deposit",currency:"USD",provider:"test",quoted_payout:"5000",asset:"USDT",network:null},{id:"b",service:"ngn_withdrawal",currency:"NGN",provider:"test",quoted_payout:"5000",asset:null,network:null}];
  const event = {id:"e",snapshot_id:"a",event_kind:"earned",fin3a_fee:"25",provider_commission:"0",provider_charge:"2",network_charge:"0",occurred_at:"2026-11-04",related_event_id:null};
  const totals = summarizeRevenue([event,{...event,id:"s",event_kind:"settled"},{...event,id:"r",event_kind:"refund",fin3a_fee:"5",provider_charge:"0",related_event_id:"e"},{...event,id:"estimate",event_kind:"commission_estimate",fin3a_fee:"0",provider_commission:"10"},{...event,id:"ngn",snapshot_id:"b",fin3a_fee:"50",provider_charge:"0"}], quotes);
  expect(totals.find(t => t.currency === "USD")).toMatchObject({gross:"25.00",net:"18.00",estimated:"10.00",volume:"5000.00",settled:"25.00"});
  expect(totals.find(t => t.currency === "NGN")).toMatchObject({gross:"50.00",net:"50.00"});
});
describe("revenue by service currency", () => {
  it("hides NGN bank services from USD", () => expect(servicesForCurrency("USD").map(s=>s[0])).not.toContain("ngn_deposit"));
  it("hides NGN withdrawals from USD", () => expect(servicesForCurrency("USD").map(s=>s[0])).not.toContain("ngn_withdrawal"));
  it("hides USD withdrawals from NGN", () => expect(servicesForCurrency("NGN").map(s=>s[0])).not.toContain("crypto_withdrawal"));
});


describe("approved customer-pays transaction pricing", () => {
  const pricedServices = ["crypto_to_ngn","crypto_to_usd","ngn_to_usd","usd_to_ngn","ngn_to_ghs","stablecoin_withdrawal"];
  const pricedSettings: FeeSetting[] = [
    ...settings,
    ...pricedServices.map(service => ({
      service: service as FeeSetting["service"], id: service + "-v1",
      rate_bps: 25, high_rate_bps: 50, threshold_usd: 5000,
      flat_ngn: 0, created_at: null,
    })),
  ];

  it.each(["BTC", "LTC", "DOGE", "BCH", "USDT", "USDC"])("deducts Breet's 0.5%% conversion fee and configured Fin3a markup from %s settlement", asset => {
    const quote = calculateIncomingCryptoConversionQuote({
      grossSettlement: "1000.00", currency: "USD", usdValue: "1000.00", asset,
    }, pricedSettings);
    expect(quote).toMatchObject({
      grossSettlement: "1000.00", providerFee: "5.00", providerFeeRateBps: 50,
      fin3aMarkup: "2.50", netCredit: "992.50", feeBearer: "user",
    });
  });

  it("uses Breet's exact verified fee when supplied and does not estimate/deduct 0.5% again", () => {
    const quote = calculateIncomingCryptoConversionQuote({
      grossSettlement: "1000.00", currency: "NGN", usdValue: "1000.00",
      asset: "BTC", providerCharge: "4.75",
    }, pricedSettings);
    expect(quote).toMatchObject({ providerFee: "4.75", fin3aMarkup: "2.50", netCredit: "992.75" });
  });

  it.each(["ngn_to_usd","usd_to_ngn","ngn_to_ghs"] as const)("charges only Fin3a markup for %s", service => {
    const quote = calculateCustomerPaysQuote({
      service, amount: "1000.00", currency: service === "usd_to_ngn" ? "USD" : "NGN",
      usdValue: "1000.00",
    }, pricedSettings);
    expect(quote).toMatchObject({
      fin3aMarkup: "2.50", providerFee: "0.00", networkFee: "0.00",
      customerDebit: "1002.50", recipientAmount: "1000.00",
    });
  });

  it.each([
    ["USDT","TRC20","4.00"],["USDT","ERC20","0.10"],["USDC","BSC","0.10"],
    ["USDT","SOL","0.30"],["USDC","BASE","0.10"],
  ] as const)("adds Breet's %s %s withdrawal fee", (asset, network, fee) => {
    const quote = calculateCustomerPaysQuote({
      service: "stablecoin_withdrawal", amount: "100.00", currency: "USD",
      usdValue: "100.00", asset, network, providerCharge: fee, providerFeeBearer: "user",
    }, pricedSettings);
    expect(quote.networkFee).toBe(fee);
    expect(quote.providerFee).toBe("0.00");
    expect(quote.customerDebit).toBe("100.25");
    expect(quote.recipientAmount).toBe((100 - Number(fee)).toFixed(2));
    expect(quote.feeBearer).toBe("user");
  });

  it("applies the flat ₦50 NGN bank withdrawal provider fee without Fin3a markup", () => {
    const quote = calculateCustomerPaysQuote({
      service: "ngn_withdrawal", amount: "5000.00", currency: "NGN", usdValue: "100.00",
    }, pricedSettings);
    expect(quote).toMatchObject({
      fin3aMarkup: "0.00", providerFee: "50.00", customerDebit: "5050.00",
      recipientAmount: "5000.00",
    });
  });

  it("requires a live Breet network fee and verified fee-bearer setting", () => {
    expect(() => calculateCustomerPaysQuote({
      service: "stablecoin_withdrawal", amount: "100.00", currency: "USD",
      usdValue: "100.00", asset: "USDT", network: "TRC20",
    }, pricedSettings)).toThrow(/current Breet network-fee quote/);
    expect(() => calculateCustomerPaysQuote({
      service: "stablecoin_withdrawal", amount: "100.00", currency: "USD",
      usdValue: "100.00", asset: "USDT", network: "TRC20", providerCharge: "1.00",
    }, pricedSettings)).toThrow(/verified Breet withdrawal fee-bearer/);
  });

  it("adds the provider fee to the customer debit only when Breet is configured to charge the business", () => {
    const quote = calculateCustomerPaysQuote({
      service: "stablecoin_withdrawal", amount: "100.00", currency: "USD",
      usdValue: "100.00", asset: "USDT", network: "TRC20",
      providerCharge: "1.00", providerFeeBearer: "business",
    }, pricedSettings);
    expect(quote.customerDebit).toBe("101.25");
    expect(quote.recipientAmount).toBe("100.00");
    expect(quote.networkFee).toBe("1.00");
    expect(quote.feeBearer).toBe("business");
  });

  it("rejects an unsupported Breet network/asset fee combination", () => {
    expect(() => calculateCustomerPaysQuote({
      service: "stablecoin_withdrawal", amount: "100.00", currency: "USD",
      usdValue: "100.00", asset: "USDT", network: "BASE", providerCharge: "1.00", providerFeeBearer: "user",
    }, pricedSettings)).toThrow();
  });

  it.each([
    ["ngn_to_usd", "USD"],
    ["usd_to_ngn", "NGN"],
    ["stablecoin_withdrawal", "NGN"],
    ["ngn_withdrawal", "USD"],
  ] as const)("rejects a %s quote debited from the wrong currency account", (service, currency) => {
    expect(() => calculateCustomerPaysQuote({
      service, amount: "100.00", currency, usdValue: "100.00",
      asset: service === "stablecoin_withdrawal" ? "USDT" : undefined,
      network: service === "stablecoin_withdrawal" ? "ERC20" : undefined,
    }, pricedSettings)).toThrow(/requires a .* debit account/);
  });
});
