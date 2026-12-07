// @vitest-environment node
import { describe, expect, it } from "vitest";
import { decryptVendorBankAccount, encryptVendorBankAccount } from "./ngn-vendor-bank-encryption.server";

const beneficiaryId = "10000000-0000-4000-8000-000000000001";
const key = Buffer.alloc(32, 7).toString("base64");

describe("NGN vendor bank account encryption", () => {
  it("round-trips a 10-digit account number using authenticated encryption", () => {
    const encrypted = encryptVendorBankAccount("0123456789", beneficiaryId, { keyVersion: "v1", key });
    expect(encrypted.keyVersion).toBe("v1");
    expect(encrypted.ciphertext.includes(Buffer.from("0123456789"))).toBe(false);
    expect(decryptVendorBankAccount(encrypted.ciphertext, beneficiaryId, "v1", key)).toBe("0123456789");
  });

  it("uses a fresh nonce for every encryption", () => {
    const first = encryptVendorBankAccount("0123456789", beneficiaryId, { keyVersion: "v1", key });
    const second = encryptVendorBankAccount("0123456789", beneficiaryId, { keyVersion: "v1", key });
    expect(first.ciphertext.equals(second.ciphertext)).toBe(false);
  });

  it("rejects ciphertext tampering and a different beneficiary ID", () => {
    const encrypted = encryptVendorBankAccount("0123456789", beneficiaryId, { keyVersion: "v1", key });
    const tampered = Buffer.from(encrypted.ciphertext);
    tampered[tampered.length - 1] = (tampered.at(-1) ?? 0) ^ 1;
    expect(() => decryptVendorBankAccount(tampered, beneficiaryId, "v1", key)).toThrow();
    expect(() => decryptVendorBankAccount(encrypted.ciphertext, "20000000-0000-4000-8000-000000000002", "v1", key)).toThrow();
  });

  it("fails closed for invalid account numbers, beneficiary IDs, key versions and keys", () => {
    expect(() => encryptVendorBankAccount("1234", beneficiaryId, { keyVersion: "v1", key })).toThrow("INVALID_NIGERIAN_ACCOUNT_NUMBER");
    expect(() => encryptVendorBankAccount("0123456789", "not-a-uuid", { keyVersion: "v1", key })).toThrow("INVALID_BENEFICIARY_ID");
    expect(() => encryptVendorBankAccount("0123456789", beneficiaryId, { keyVersion: "latest", key })).toThrow("INVALID_ENCRYPTION_KEY_VERSION");
    expect(() => encryptVendorBankAccount("0123456789", beneficiaryId, { keyVersion: "v1", key: "bad" })).toThrow("INVALID_VENDOR_BANK_ENCRYPTION_KEY");
    expect(() => encryptVendorBankAccount("0123456789", beneficiaryId, { keyVersion: "v1", key: "" })).toThrow("VENDOR_BANK_ENCRYPTION_NOT_CONFIGURED");
  });

  it("rejects malformed ciphertext before decryption", () => {
    expect(() => decryptVendorBankAccount(Buffer.from("short"), beneficiaryId, "v1", key)).toThrow("INVALID_VENDOR_BANK_CIPHERTEXT");
  });
});
