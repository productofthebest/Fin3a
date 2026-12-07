import { createFileRoute } from "@tanstack/react-router";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { Loader2, RefreshCw, ShieldAlert, WalletCards } from "lucide-react";
import { toast } from "sonner";
import { AppShell } from "@/components/app-shell";
import { AdminShell } from "@/components/admin-shell";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Switch } from "@/components/ui/switch";
import { getIsAdmin } from "@/lib/admin.functions";
import { getAdminCryptoAssets, setCryptoAssetEnabled, syncBreetCryptoAssets } from "@/lib/breet-crypto.functions";
import { pageMeta } from "@/lib/page-meta";

export const Route = createFileRoute("/_authenticated/admin-crypto")({
  head: () => pageMeta("Crypto assets", "Manage Breet-supported crypto deposit assets and networks."),
  ssr: false,
  component: AdminCryptoPage,
});

function AdminCryptoPage() {
  const access = useQuery({ queryKey: ["admin", "is-admin"], queryFn: () => getIsAdmin() });
  const queryClient = useQueryClient();
  const assets = useQuery({
    queryKey: ["admin", "crypto-assets"],
    queryFn: () => getAdminCryptoAssets(),
    enabled: access.data === true,
  });
  const refresh = () => queryClient.invalidateQueries({ queryKey: ["admin", "crypto-assets"] });
  const sync = useMutation({
    mutationFn: () => syncBreetCryptoAssets(),
    onSuccess: (result) => { toast.success(`Synced ${result.synced} Breet assets`); refresh(); },
    onError: (error: Error) => toast.error(error.message),
  });
  const toggle = useMutation({
    mutationFn: (input: { assetId: string; active: boolean }) => setCryptoAssetEnabled({ data: input }),
    onSuccess: () => { toast.success("Crypto asset updated"); refresh(); queryClient.invalidateQueries({ queryKey: ["accounts", "overview"] }); },
    onError: (error: Error) => toast.error(error.message),
  });

  if (access.isPending) return <AppShell><Loader2 className="mx-auto mt-16 size-6 animate-spin" /></AppShell>;
  if (access.data !== true) return <AppShell><div className="mx-auto mt-16 max-w-md text-center"><ShieldAlert className="mx-auto size-8 text-muted-foreground" /><h1 className="mt-3 text-2xl font-semibold">Administrators only</h1><p className="mt-2 text-sm text-muted-foreground">This page is not available for your account.</p></div></AppShell>;

  return <AdminShell section="crypto">
    <header className="flex flex-wrap items-start justify-between gap-4">
      <div><p className="text-sm text-primary">Wallet configuration</p><h1 className="mt-1 text-3xl font-bold">Crypto assets</h1><p className="mt-2 text-sm text-muted-foreground">Manage which Breet-supported coins and networks appear in customer wallets.</p></div>
      <Button onClick={() => sync.mutate()} disabled={!assets.data?.providerConfigured || sync.isPending}><RefreshCw className={sync.isPending ? "mr-2 size-4 animate-spin" : "mr-2 size-4"} />Sync from Breet</Button>
    </header>
    {assets.isError ? <p role="alert" className="mt-6 text-destructive">Could not load crypto assets.</p> : assets.isPending || !assets.data ? <Loader2 className="mx-auto mt-10 size-6 animate-spin" /> : <>
      <div className="mt-6 rounded-xl border border-border bg-muted/30 p-4 text-sm">
        <p className="font-medium">Breet environment: {assets.data.environment}</p>
        {assets.data.providerConfigured
          ? <p className="mt-1 text-muted-foreground">Provider credentials are present. Sync retrieves the live deposit asset catalogue; only provider-issued addresses can be generated.</p>
          : <p className="mt-1 text-muted-foreground">Breet is not configured yet. Add BREET_APP_ID and BREET_APP_SECRET as server-side secrets before syncing or generating addresses.</p>}
      </div>
      <Card className="mt-6">
        <CardHeader><CardTitle className="flex items-center gap-2 text-base"><WalletCards className="size-4" />Supported deposit assets and networks</CardTitle></CardHeader>
        <CardContent>
          {assets.data.assets.length === 0 ? <p className="text-sm text-muted-foreground">No Breet assets have been synced yet.</p> : <div className="divide-y divide-border">
            {assets.data.assets.map(asset => <div key={asset.id} className="flex flex-wrap items-center justify-between gap-3 py-3">
              <div className="min-w-0">
                <p className="font-medium">{asset.name} <span className="text-muted-foreground">({asset.symbol})</span></p>
                <p className="text-xs text-muted-foreground">{asset.network} · Minimum deposit: ${Number(asset.min_deposit ?? 0).toLocaleString()} USD</p>
                <p className="text-xs text-muted-foreground">{asset.provider_is_active ? "Available from Breet" : "Currently unavailable from Breet"} · {asset.active ? "Visible to customers" : "Hidden from customers"}</p>
              </div>
              <div className="flex items-center gap-2">
                <span className="text-xs text-muted-foreground">{asset.active ? "Enabled" : "Disabled"}</span>
                <Switch checked={asset.active} disabled={!asset.provider_is_active || toggle.isPending} onCheckedChange={active => toggle.mutate({ assetId: asset.id, active })} aria-label={`Enable ${asset.symbol} on ${asset.network}`} />
              </div>
            </div>)}
          </div>}
        </CardContent>
      </Card>
      <Card className="mt-6">
        <CardHeader><CardTitle className="text-base">Previous Breet deposit addresses</CardTitle></CardHeader>
        <CardContent>
          {assets.data.addressHistory.length === 0 ? <p className="text-sm text-muted-foreground">No provider-side address changes have been recorded.</p> :
            <div className="divide-y divide-border">
              {assets.data.addressHistory.map((entry: { id: string; user_id: string; asset_id: string; provider_wallet_id: string; address: string; replaced_at: string }) => <div key={entry.id} className="grid gap-1 py-3 text-xs sm:grid-cols-2">
                <div className="min-w-0"><p className="font-medium">Previous address</p><p className="break-all font-mono text-muted-foreground">{entry.address}</p></div>
                <div className="min-w-0 text-muted-foreground"><p>User: {entry.user_id}</p><p>Asset: {entry.asset_id}</p><p>Replaced: {new Date(entry.replaced_at).toLocaleString()}</p></div>
              </div>)}
            </div>}
        </CardContent>
      </Card>
      <p className="mt-4 text-xs text-muted-foreground">Removing an option disables it for new wallet address generation. Existing addresses and transaction history are retained. Sync again when Breet adds or removes supported assets.</p>
    </>}
  </AdminShell>;
}
