import { describe, expect, it } from "vitest";
import { convertNgnUsdPrincipal } from "./currency-swap-money";

describe("exact NGN/USD conversion arithmetic", () => {
  it("converts NGN to USD with half-up minor-unit rounding", () => {
    expect(convertNgnUsdPrincipal("1400.00", "1400.00000000", "NGN")).toMatchObject({
      destinationAmount: "1.00", usdValue: "1.00",
    });
  });
  it("converts USD to NGN without floating-point multiplication", () => {
    expect(convertNgnUsdPrincipal("1.25", "1500.12500000", "USD").destinationAmount).toBe("1875.16");
  });
  it("preserves small but valid destination amounts", () => {
    expect(convertNgnUsdPrincipal("0.01", "2.00000000", "USD").destinationAmount).toBe("0.02");
  });
  it("rejects unsupported precision and non-positive values", () => {
    expect(() => convertNgnUsdPrincipal("1.001", "1400", "NGN")).toThrow();
    expect(() => convertNgnUsdPrincipal("1.00", "0", "NGN")).toThrow();
    expect(() => convertNgnUsdPrincipal("0.00", "1400", "NGN")).toThrow();
  });
});
