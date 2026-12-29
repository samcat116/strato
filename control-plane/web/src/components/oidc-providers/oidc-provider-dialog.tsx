"use client";

import { useState } from "react";
import { changedFields } from "@/lib/changed-fields";
import { CheckboxField } from "@/components/ui/checkbox-field";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import {
  useCreateOIDCProvider,
  useUpdateOIDCProvider,
  oidcProviderErrorMessage,
} from "@/lib/hooks/use-oidc-providers";
import { toast } from "sonner";
import {
  OIDCAccessFields,
  oidcAccessDraft,
  oidcAccessProblem,
  oidcAccessValues,
} from "./oidc-access-fields";
import type { OIDCProvider, UpdateOIDCProviderRequest } from "@/types/api";

interface OIDCProviderDialogProps {
  orgId: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** When set, the dialog edits this provider instead of creating one. */
  provider?: OIDCProvider | null;
  /** Whether the user may choose the roles and groups that a sign-in gives. */
  canSetAccess?: boolean;
}

const DEFAULT_SCOPES = "openid profile email";

// A shared minimum height keeps the dialog still between tabs.
const TAB_PANEL = "space-y-4 sm:min-h-[22rem]";

export function OIDCProviderDialog({
  orgId,
  open,
  onOpenChange,
  provider,
  canSetAccess = true,
}: OIDCProviderDialogProps) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="xl">
        {/* Radix unmounts the content when closed, so the form below mounts
            fresh on every open and its useState initializers do the prefill. */}
        <ProviderForm
          key={provider?.id ?? "create"}
          orgId={orgId}
          provider={provider}
          canSetAccess={canSetAccess}
          onOpenChange={onOpenChange}
        />
      </DialogContent>
    </Dialog>
  );
}

function ProviderForm({
  orgId,
  provider,
  canSetAccess,
  onOpenChange,
}: {
  orgId: string;
  provider?: OIDCProvider | null;
  canSetAccess: boolean;
  onOpenChange: (open: boolean) => void;
}) {
  const isEdit = !!provider;
  const createProvider = useCreateOIDCProvider(orgId);
  const updateProvider = useUpdateOIDCProvider(orgId);
  const isPending = createProvider.isPending || updateProvider.isPending;

  const [name, setName] = useState(provider?.name ?? "");
  const [clientID, setClientID] = useState(provider?.clientID ?? "");
  const [clientSecret, setClientSecret] = useState("");
  const [discoveryURL, setDiscoveryURL] = useState(provider?.discoveryURL ?? "");
  const [authorizationEndpoint, setAuthorizationEndpoint] = useState(
    provider?.authorizationEndpoint ?? ""
  );
  const [tokenEndpoint, setTokenEndpoint] = useState(
    provider?.tokenEndpoint ?? ""
  );
  const [userinfoEndpoint, setUserinfoEndpoint] = useState(
    provider?.userinfoEndpoint ?? ""
  );
  const [jwksURI, setJwksURI] = useState(provider?.jwksURI ?? "");
  const [endSessionEndpoint, setEndSessionEndpoint] = useState(
    provider?.endSessionEndpoint ?? ""
  );
  const [scopes, setScopes] = useState(
    provider ? provider.scopes.join(" ") : DEFAULT_SCOPES
  );
  const [useNonce, setUseNonce] = useState(provider?.useNonce ?? true);
  const [access, setAccess] = useState(() => oidcAccessDraft(provider));
  const [tab, setTab] = useState("connection");

  const values = {
    name: name.trim(),
    clientID: clientID.trim(),
    discoveryURL: discoveryURL.trim(),
    authorizationEndpoint: authorizationEndpoint.trim(),
    tokenEndpoint: tokenEndpoint.trim(),
    userinfoEndpoint: userinfoEndpoint.trim(),
    jwksURI: jwksURI.trim(),
    endSessionEndpoint: endSessionEndpoint.trim(),
    scopes: scopes.trim().split(/[\s,]+/).filter(Boolean),
    useNonce,
    ...oidcAccessValues(access),
  };
  const [initial] = useState(values);

  const connectionProblem = () => {
    if (!values.name) return "Please enter a display name for the provider";
    if (!values.clientID) return "Please enter the client ID";
    if (!isEdit && !clientSecret.trim()) {
      return "Please enter the client secret";
    }
    if (
      !values.discoveryURL &&
      (!values.authorizationEndpoint || !values.tokenEndpoint || !values.jwksURI)
    ) {
      return "Provide a discovery URL, or authorization endpoint, token endpoint, and JWKS URI";
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    const problem = connectionProblem();
    if (problem) {
      setTab("connection");
      toast.error(problem);
      return;
    }
    const accessProblem = oidcAccessProblem(access);
    if (accessProblem) {
      setTab("access");
      toast.error(accessProblem);
      return;
    }

    try {
      if (isEdit && provider) {
        const data: UpdateOIDCProviderRequest = {
          // An emptied URL is sent as "", which the backend takes as a clear.
          ...changedFields(initial, values),
          // Always sent: it makes the backend read the discovery document
          // again, so saving also picks up endpoints the provider has moved.
          discoveryURL: values.discoveryURL,
        };
        if (values.scopes.length === 0) delete data.scopes;
        // Blank secret means "keep the current one"
        if (clientSecret.trim()) {
          data.clientSecret = clientSecret.trim();
        }
        await updateProvider.mutateAsync({ providerId: provider.id, data });
        toast.success(`Provider "${name.trim()}" updated`);
      } else {
        await createProvider.mutateAsync({
          name: name.trim(),
          clientID: clientID.trim(),
          clientSecret: clientSecret.trim(),
          discoveryURL: discoveryURL.trim() || undefined,
          authorizationEndpoint: authorizationEndpoint.trim() || undefined,
          tokenEndpoint: tokenEndpoint.trim() || undefined,
          userinfoEndpoint: userinfoEndpoint.trim() || undefined,
          jwksURI: jwksURI.trim() || undefined,
          endSessionEndpoint: endSessionEndpoint.trim() || undefined,
          scopes: values.scopes.length > 0 ? values.scopes : undefined,
          enabled: true,
          useNonce,
          ...oidcAccessValues(access),
          groupsClaim: values.groupsClaim || undefined,
        });
        toast.success(`Provider "${name.trim()}" created`);
      }
      onOpenChange(false);
    } catch (error) {
      toast.error(
        oidcProviderErrorMessage(
          error,
          isEdit ? "Failed to update provider" : "Failed to create provider"
        )
      );
    }
  };

  return (
    <>
      <DialogHeader>
        <DialogTitle
          info={
            isEdit
              ? undefined
              : "Lets members sign in with Okta, Entra ID, Google Workspace or another OpenID Connect provider."
          }
        >
          {isEdit ? `Edit ${provider?.name}` : "Create SSO Provider"}
        </DialogTitle>
      </DialogHeader>

      <DialogForm
        onSubmit={handleSubmit}
        disabled={isPending}
        footer={
          <DialogSubmitFooter
            submitLabel={isEdit ? "Save Changes" : "Create Provider"}
            pendingLabel={isEdit ? "Saving..." : "Creating..."}
            isPending={isPending}
            onCancel={() => onOpenChange(false)}
          />
        }
      >
        <Tabs value={tab} onValueChange={setTab} className="gap-4">
          <TabsList>
            <TabsTrigger value="connection">Connection</TabsTrigger>
            <TabsTrigger value="access">Access</TabsTrigger>
          </TabsList>
          <TabsContent value="connection" className={TAB_PANEL}>
            <div className="grid gap-4 sm:grid-cols-3">
              <Field
                id="oidcName"
                label="Display Name"
                hint={`Shown at sign-in as “Continue with ${name.trim() || "..."}”.`}
              >
                <Input
                  id="oidcName"
                  placeholder="e.g. Okta"
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                />
              </Field>
              <Field
                id="oidcClientID"
                label="Client ID"
              >
                <Input
                  id="oidcClientID"
                  value={clientID}
                  onChange={(e) => setClientID(e.target.value)}
                  className="font-mono"
                />
              </Field>
              <Field
                id="oidcClientSecret"
                label="Client Secret"
              >
                <Input
                  id="oidcClientSecret"
                  type="password"
                  autoComplete="off"
                  placeholder={isEdit ? "Leave blank to keep it" : ""}
                  value={clientSecret}
                  onChange={(e) => setClientSecret(e.target.value)}
                  className="font-mono"
                />
              </Field>
              <Field
                id="oidcDiscoveryURL"
                label="Discovery URL"
                className="sm:col-span-2"
              >
                <Input
                  id="oidcDiscoveryURL"
                  placeholder="https://idp.example.com/.well-known/openid-configuration"
                  value={discoveryURL}
                  onChange={(e) => setDiscoveryURL(e.target.value)}
                />
              </Field>
              <Field
                id="oidcScopes"
                label="Scopes (separated by spaces)"
              >
                <Input
                  id="oidcScopes"
                  placeholder={DEFAULT_SCOPES}
                  value={scopes}
                  onChange={(e) => setScopes(e.target.value)}
                  className="font-mono"
                />
              </Field>
            </div>

            <div className="space-y-4 border-t border-border pt-4">
              <WithInfo
                label="Endpoints"
                info="Filled in for you if you give a discovery URL. If not, enter the authorization and token endpoints and the JWKS URI."
              >
                <p className="text-sm font-medium">Endpoints</p>
              </WithInfo>
              <div className="grid gap-4 sm:grid-cols-3">
                <Field
                  id="oidcAuthEndpoint"
                  label="Authorization Endpoint"
                >
                  <Input
                    id="oidcAuthEndpoint"
                    placeholder="https://idp.example.com/authorize"
                    value={authorizationEndpoint}
                    onChange={(e) => setAuthorizationEndpoint(e.target.value)}
                  />
                </Field>
                <Field
                  id="oidcTokenEndpoint"
                  label="Token Endpoint"
                >
                  <Input
                    id="oidcTokenEndpoint"
                    placeholder="https://idp.example.com/token"
                    value={tokenEndpoint}
                    onChange={(e) => setTokenEndpoint(e.target.value)}
                  />
                </Field>
                <Field
                  id="oidcJwksURI"
                  label="JWKS URI"
                >
                  <Input
                    id="oidcJwksURI"
                    placeholder="https://idp.example.com/jwks.json"
                    value={jwksURI}
                    onChange={(e) => setJwksURI(e.target.value)}
                  />
                </Field>
                <Field
                  id="oidcUserinfoEndpoint"
                  label="Userinfo Endpoint (optional)"
                >
                  <Input
                    id="oidcUserinfoEndpoint"
                    placeholder="https://idp.example.com/userinfo"
                    value={userinfoEndpoint}
                    onChange={(e) => setUserinfoEndpoint(e.target.value)}
                  />
                </Field>
                <Field
                  id="oidcEndSessionEndpoint"
                  label="End Session Endpoint (optional)"
                  hint="Signs out of the provider on logout."
                >
                  <Input
                    id="oidcEndSessionEndpoint"
                    placeholder="https://idp.example.com/logout"
                    value={endSessionEndpoint}
                    onChange={(e) => setEndSessionEndpoint(e.target.value)}
                  />
                </Field>
                <CheckboxField
                  id="oidcUseNonce"
                  label="Require nonce"
                  hint="Uncheck only if the provider never returns it."
                  info="A provider that never returns the nonce, such as Discord, would fail every sign-in."
                  checked={useNonce}
                  onCheckedChange={setUseNonce}
                />
              </div>
            </div>
          </TabsContent>
          <TabsContent value="access" className={TAB_PANEL}>
            {canSetAccess ? (
              <OIDCAccessFields
                orgId={orgId}
                value={access}
                onChange={setAccess}
              />
            ) : (
              <p className="text-sm text-muted-foreground">
                People who sign in become members without a role. Giving them
                roles or groups needs permission to manage access.
              </p>
            )}
          </TabsContent>
        </Tabs>
      </DialogForm>
    </>
  );
}
