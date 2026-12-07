export type VendorSettlementProviderResult =
  | { outcome: "successful"; providerReference: string; currency: string; amount: number; transferId: string }
  | { outcome: "pending" }
  | { outcome: "rejected"; errorCode: string }
  | { outcome: "unknown"; errorCode: string };

export interface VendorSettlementProvider {
  readonly enabled: boolean;
  submit(input: {
    providerReference: string;
    amount: number;
    currency: "NGN";
    beneficiaryId: string;
  }): Promise<VendorSettlementProviderResult>;
  reconcile?(input: { providerReference: string }): Promise<VendorSettlementProviderResult>;
}

// Fail closed in every production environment until a separately reviewed provider integration is approved.
export const disabledVendorSettlementProvider: VendorSettlementProvider = {
  enabled: false,
  async submit() {
    return { outcome: "unknown", errorCode: "PROVIDER_DISABLED" };
  },
  async reconcile() {
    return { outcome: "unknown", errorCode: "PROVIDER_DISABLED" };
  },
};
