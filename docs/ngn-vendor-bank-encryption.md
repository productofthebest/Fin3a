# NGN vendor bank account encryption

The vendor beneficiary bank account number must be encrypted on the server before it is written to `public.split_bill_vendor_bank_secrets`.

## Cipher format

- AES-256-GCM authenticated encryption.
- Fresh 96-bit nonce for every encryption.
- 128-bit authentication tag.
- Stored `account_number_ciphertext` bytes are packed as nonce || tag || ciphertext.
- Beneficiary UUID is authenticated as additional data, preventing ciphertext from being moved to another beneficiary.
- The database `encryption_key_version` column stores the selected version (for example, `v1`).

## Runtime configuration

Configure these values in the deployment's server-side secret manager, not in source control, client/Vite variables, or a checked-in `.env` file:

- `FIN3A_VENDOR_BANK_ENCRYPTION_KEY_VERSION`: active version, e.g. `v1`.
- `FIN3A_VENDOR_BANK_ENCRYPTION_KEY_V1`: base64 encoding of exactly 32 cryptographically random bytes.

For a later rotation, provision a new versioned key (for example, `FIN3A_VENDOR_BANK_ENCRYPTION_KEY_V2`), switch the active version to `v2`, and retain the old key until all records encrypted with `v1` have been re-encrypted and verified. Do not overwrite an old key in place.

The module fails closed when the active version or corresponding key is absent or invalid. It does not generate keys, log plaintext, or fall back to an unencrypted value.

## Important deployment boundary

This module provides application-layer encryption using a runtime-injected secret. It is not a managed KMS integration by itself. Production rollout still requires the deployment secret manager's access controls, backup/recovery and rotation procedures, and a verified server-only call path. Never expose these environment variables to `VITE_*` client configuration.

No production secret has been created or installed by this change.
