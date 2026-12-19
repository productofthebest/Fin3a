import { describe, expect, it } from "vitest";
import { isValidFiatAmountInput } from "@/lib/fiat-amount";

describe("wallet fiat amount input", () => {
  it.each(["1", "1.2", "1.23", "1000000000.00"])("accepts valid amount %s", (amount) => {
    expect(isValidFiatAmountInput(amount)).toBe(true);
  });

  it.each(["", "0", "0.00", "-1", "1.", ".50", "1.234", "1e3", "10000000000", " 1.00 "])(
    "rejects invalid amount %s",
    (amount) => {
      expect(isValidFiatAmountInput(amount)).toBe(false);
    },
  );
});
