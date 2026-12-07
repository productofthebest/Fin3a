// Server-only AES-256-GCM encryption for Nigerian vendor bank account numbers.
// Store the returned packed ciphertext and keyVersion in split_bill_vendor_bank_secrets.
// The key must be injected by the deployment secret manager, never committed to source.
import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";

const ALGORITHM = "aes-256-gcm";
const VERSION_PATTERN = /^v[1-9][0-9]{0,3}$/;
const BENEFICIARY_ID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const ACCOUNT_NUMBER_PATTERN = /^[0-9]{10}$/;
const IV_BYTES = 12;
const TAG_BYTES = 16;

export type EncryptedVendorBankAccount = {
  ciphertext: Buffer;
  keyVersion: string;
};

function readKey(version: string, suppliedKey?: string): Buffer {
  if (!VERSION_PATTERN.test(version)) throw new Error("INVALID_ENCRYPTION_KEY_VERSION");
  const encoded = suppliedKey ?? process.env[`FIN3A_VENDOR_BANK_ENCRYPTION_KEY_${version.toUpperCase()}`];
  if (!encoded) throw new Error("VENDOR_BANK_ENCRYPTION_NOT_CONFIGURED");
  const key = Buffer.from(encoded, "base64");
  if (key.length !== 32) throw new Error("INVALID_VENDOR_BANK_ENCRYPTION_KEY");
  return key;
}

function aad(beneficiaryId: string): Buffer {
  if (!BENEFICIARY_ID_PATTERN.test(beneficiaryId)) throw new Error("INVALID_BENEFICIARY_ID");
  return Buffer.from(`fin3a:ngn-vendor-beneficiary:${beneficiaryId.toLowerCase()}:v1`, "utf8");
}

/** Encrypts exactly one Nigerian 10-digit bank account number. */
export function encryptVendorBankAccount(
  accountNumber: string,
  beneficiaryId: string,
  options: { keyVersion?: string; key?: string } = {},
): EncryptedVendorBankAccount {
  if (!ACCOUNT_NUMBER_PATTERN.test(accountNumber)) throw new Error("INVALID_NIGERIAN_ACCOUNT_NUMBER");
  const keyVersion = options.keyVersion ?? process.env["FIN3A_VENDOR_BANK_ENCRYPTION_KEY_VERSION"];
  if (!keyVersion) throw new Error("VENDOR_BANK_ENCRYPTION_NOT_CONFIGURED");
  const key = readKey(keyVersion, options.key);
  const iv = randomBytes(IV_BYTES);
  const cipher = createCipheriv(ALGORITHM, key, iv);
  cipher.setAAD(aad(beneficiaryId));
  const encrypted = Buffer.concat([cipher.update(accountNumber, "utf8"), cipher.final()]);
  const tag = cipher.getAuthTag();
  // Packed format: 12-byte nonce || 16-byte GCM tag || ciphertext.
  return { ciphertext: Buffer.concat([iv, tag, encrypted]), keyVersion };
}

/** Decrypts only when the caller supplies the beneficiary ID bound into the AAD. */
export function decryptVendorBankAccount(
  packedCiphertext: Buffer | Uint8Array,
  beneficiaryId: string,
  keyVersion: string,
  key?: string,
): string {
  const packed = Buffer.from(packedCiphertext);
  if (packed.length !== IV_BYTES + TAG_BYTES + 10) throw new Error("INVALID_VENDOR_BANK_CIPHERTEXT");
  const secret = readKey(keyVersion, key);
  const iv = packed.subarray(0, IV_BYTES);
  const tag = packed.subarray(IV_BYTES, IV_BYTES + TAG_BYTES);
  const encrypted = packed.subarray(IV_BYTES + TAG_BYTES);
  const decipher = createDecipheriv(ALGORITHM, secret, iv);
  decipher.setAAD(aad(beneficiaryId));
  decipher.setAuthTag(tag);
  const plaintext = Buffer.concat([decipher.update(encrypted), decipher.final()]).toString("utf8");
  if (!ACCOUNT_NUMBER_PATTERN.test(plaintext)) throw new Error("INVALID_VENDOR_BANK_CIPHERTEXT");
  return plaintext;
}
