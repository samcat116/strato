"use client";

import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { InfoTip } from "@/components/ui/info-tip";
import { errorMessage } from "@/lib/errors";
import { useAccessPolicyPreview } from "@/lib/hooks";
import { createRequest, type PolicyDraft } from "./policy-model";

/**
 * What signs in as the service accounts that a policy makes system admin. The
 * admins of their projects chose these identities, and each becomes system admin.
 */
export function SystemAdminSignIns({ draft, replaces }: { draft: PolicyDraft; replaces?: string }) {
  const accounts = draft.who.filter(({ type }) => type === "service_account");
  const { data, error } = useAccessPolicyPreview(
    accounts.length === 0
      ? null
      : {
          // The answer doesn't depend on the name, which may not be there yet.
          ...createRequest({ ...draft, name: "unnamed-policy", description: "", until: null }),
          ...(replaces && { replaces }),
        }
  );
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
        ) : !data ? (
          <p className="text-muted-foreground">Checking…</p>
        ) : (
          accounts.map((account) => {
            const signIns = data.signIns?.filter(({ serviceAccountId }) => serviceAccountId === account.id);
            return (
              <div key={account.id} className="space-y-1">
                <p className="font-medium">{account.name ?? account.id}</p>
                {!signIns?.length && <p className="text-muted-foreground">Nothing signs in as it yet.</p>}
                <ul className="space-y-1">
                  {signIns?.map(({ kind, identity, issuer }) => (
                    <li key={`${issuer} ${identity}`} className="break-all font-mono text-xs">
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
