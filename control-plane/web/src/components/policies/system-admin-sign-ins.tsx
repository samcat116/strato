"use client";

import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { InfoTip } from "@/components/ui/info-tip";
import { errorMessage } from "@/lib/errors";
import { useAccessPolicyPreview } from "@/lib/hooks";
import { createRequest, type PolicyDraft } from "./policy-model";

type SignIns = ReturnType<typeof useSystemAdminSignIns>;

/**
 * What signs in as the service accounts that a policy makes system admin. The
 * admins of their projects chose these identities, and each becomes system admin.
 * So a save says which ones were on the page, and the server refuses any other.
 */
export function useSystemAdminSignIns(draft: PolicyDraft, isForInstallation: boolean, replaces?: string) {
  const accounts = isForInstallation ? draft.who.filter(({ type }) => type === "service_account") : [];
  const { data, error, isPlaceholderData, refetch } = useAccessPolicyPreview(
    accounts.length === 0
      ? null
      : {
          // The answer doesn't depend on the name, which may not be there yet. A name
          // that another policy has would be refused, so this is one that nobody picks.
          ...createRequest({ ...draft, name: `sign-ins-of-${accounts[0].id}`, description: "", until: null }),
          ...(replaces && { replaces }),
        }
  );
  return {
    accounts,
    signIns: data?.signIns,
    error,
    isLoading: accounts.length > 0 && !error && (!data || isPlaceholderData),
    /** What a save adds to the policy. */
    confirmation: accounts.length > 0 ? { confirmedSignIns: data?.signIns?.map(({ id }) => id) ?? [] } : {},
    /** Asks again after a save that was refused. */
    refresh: () => (accounts.length > 0 ? void refetch() : undefined),
  };
}

export function SystemAdminSignIns({ accounts, signIns: all, error }: SignIns) {
  if (accounts.length === 0) return null;
  return (
    <Card>
      <CardHeader>
        <CardTitle className="flex items-center gap-1.5 text-base">
          What signs in
          <InfoTip label="What signs in">
            Whoever holds one of these identities becomes system admin too. From then on, only
            system admins can change them, or change or delete the service account.
          </InfoTip>
        </CardTitle>
      </CardHeader>
      <CardContent className="space-y-4 text-sm" aria-live="polite">
        {error ? (
          <p className="text-destructive">{errorMessage(error, "The identities couldn't be loaded")}</p>
        ) : !all ? (
          <p className="text-muted-foreground">Checking…</p>
        ) : (
          accounts.map((account) => {
            const signIns = all.filter(({ serviceAccountId }) => serviceAccountId === account.id);
            return (
              <div key={account.id} className="space-y-1">
                <p className="font-medium">{account.name ?? account.id}</p>
                {signIns.length === 0 && <p className="text-muted-foreground">Nothing signs in as it yet.</p>}
                <ul className="space-y-1">
                  {signIns.map(({ id, kind, identity, issuer }) => (
                    <li key={id} className="break-all font-mono text-xs">
                      {identity}
                      {kind === "oidc" && <span className="text-muted-foreground"> from {issuer}</span>}
                    </li>
                  ))}
                </ul>
              </div>
            );
          })
        )}
      </CardContent>
    </Card>
  );
}
