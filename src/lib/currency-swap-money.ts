import { decimalUnits, minorUnits } from "./transaction-fees";

const RATE_PRECISION = 8;
const RATE_SCALE = 10n ** BigInt(RATE_PRECISION);

function rateUnits(rate: string): bigint {
  if (!/^\\d+(?:\\.\\d{1,8})?$/.test(rate)) throw new Error("Invalid exchange rate");
  const [whole, fraction = ""] = rate.split(".");
  const units = BigInt(whole) * RATE_SCALE + BigInt(fraction.padEnd(RATE_PRECISION, "0"));
  if (units <= 0n) throw new Error("Invalid exchange rate");
  return units;
}

function divideHalfUp(numerator: bigint, denominator: bigint): bigint {
  if (denominator <= 0n) throw new Error("Invalid exchange rate");
  return (numerator + denominator / 2n) / denominator;
}

/** Convert two-decimal fiat principal using an NGN-per-USD rate (up to 8 decimals). */
export function convertNgnUsdPrincipal(amount: string, rate: string, fromCurrency: "NGN" | "USD") {
  const principalMinor = minorUnits(amount);
  if (principalMinor <= 0n) throw new Error("Amount must be positive");
  const rateScaled = rateUnits(rate);
  const destinationMinor = fromCurrency === "NGN"
    ? divideHalfUp(principalMinor * RATE_SCALE, rateScaled)
    : divideHalfUp(principalMinor * rateScaled, RATE_SCALE);
  if (destinationMinor <= 0n) throw new Error("Amount is too small to convert");
  const usdValueMinor = fromCurrency === "USD"
    ? principalMinor
    : divideHalfUp(principalMinor * RATE_SCALE, rateScaled);
  return {
    destinationAmount: decimalUnits(destinationMinor),
    usdValue: decimalUnits(usdValueMinor),
    principalMinor: principalMinor.toString(),
  };
}
