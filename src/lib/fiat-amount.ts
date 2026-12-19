/** Shared strict two-decimal fiat amount validation for wallet quote inputs. */
export function isValidFiatAmountInput(value: string): boolean {
  if (!/^\d+(?:\.\d{1,2})?$/.test(value)) return false;
  const [whole] = value.split(".");
  return whole.length <= 10 && !/^0+(?:\.0{1,2})?$/.test(value);
}
