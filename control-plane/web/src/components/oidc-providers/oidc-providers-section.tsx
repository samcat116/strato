"use client";

import { useState } from "react";
import { FlaskConical, Pencil, Plus, Power, Trash2 } from "lucide-react";
import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { CopyButton } from "@/components/ui/copy-button";
import { WithInfo } from "@/components/ui/info-tip";
import { oidcGivesAccess } from "./oidc-access-fields";
import { OIDCProviderDialog } from "./oidc-provider-dialog";
import {
  useOIDCProviders,
  useUpdateOIDCProvider,
  useDeleteOIDCProvider,
  useTestOIDCProvider,
  oidcProviderErrorMessage,
} from "@/lib/hooks/use-oidc-providers";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { ssoLinkFor } from "@/lib/sso-link";
import { confirmAction } from "@/providers/confirmation-provider";
import { toast } from "sonner";
import type { OIDCProvider } from "@/types/api";

const LOCKED =
  "This provider gives people roles or groups, so changing it needs permission to manage access";

interface OIDCProvidersSectionProps {
  orgId: string;
  /** The saved name, which the sign-in link carries. */
  orgName?: string;
  canManage: boolean;
}

export function OIDCProvidersSection({
  orgId,
  orgName,
  canManage,
}: OIDCProvidersSectionProps) {
  // Choosing who gets a role or a group at sign-in is a permission of its own,
  // and so is every setting of a provider that gives one.
  const { permissions } = usePermissions([
    {
      key: "set_policy",
      action: "iam:setPolicy",
      node: { type: "organization", id: orgId },
    },
  ]);
  const canSetAccess = permissions.set_policy ?? false;
  const [dialogOpen, setDialogOpen] = useState(false);
  const [editTarget, setEditTarget] = useState<OIDCProvider | null>(null);
  const { data: providers = [], isLoading } = useOIDCProviders(orgId);
  const enabledCount = providers.filter((provider) => provider.enabled).length;
  const signInLink =
    orgName && enabledCount > 0
      ? ssoLinkFor(window.location.origin, orgName)
      : null;
  const updateProvider = useUpdateOIDCProvider(orgId);
  const deleteProvider = useDeleteOIDCProvider(orgId);
  const testProvider = useTestOIDCProvider(orgId);
  const [togglePendingId, setTogglePendingId] = useState<string | null>(null);
  const [testPendingId, setTestPendingId] = useState<string | null>(null);

  const handleToggleEnabled = async (provider: OIDCProvider) => {
    setTogglePendingId(provider.id);
    try {
      await updateProvider.mutateAsync({
        providerId: provider.id,
        data: { enabled: !provider.enabled },
      });
      toast.success(
        `Provider "${provider.name}" ${provider.enabled ? "disabled" : "enabled"}`
      );
    } catch (error) {
      toast.error(oidcProviderErrorMessage(error, "Failed to update provider"));
    } finally {
      setTogglePendingId(null);
    }
  };

  const handleTest = async (provider: OIDCProvider) => {
    setTestPendingId(provider.id);
    try {
      const result = await testProvider.mutateAsync(provider.id);
      if (result.valid) {
        toast.success(result.message);
      } else {
        toast.error(result.message);
      }
    } catch (error) {
      toast.error(
        oidcProviderErrorMessage(error, "Failed to test provider configuration")
      );
    } finally {
      setTestPendingId(null);
    }
  };

  const handleDelete = async (provider: OIDCProvider) => {
    const confirmed = await confirmAction({
      title: `Delete ${provider.name}?`,
      description:
        "Members can no longer sign in with this provider. This can't be undone. A provider that user accounts are linked to can't be deleted.",
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    try {
      await deleteProvider.mutateAsync(provider.id);
      toast.success(`Provider "${provider.name}" deleted`);
    } catch (error) {
      toast.error(oidcProviderErrorMessage(error, "Failed to delete provider"));
    }
  };

  const openCreate = () => {
    setEditTarget(null);
    setDialogOpen(true);
  };

  const openEdit = (provider: OIDCProvider) => {
    setEditTarget(provider);
    setDialogOpen(true);
  };

  return (
    <Card className="bg-card border-border">
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle
          className="text-lg font-semibold text-foreground"
          info="OpenID Connect providers that members can sign in with. To use one, they open the sign-in link, or choose “Sign in with SSO” and enter this organization's name."
        >
          SSO Providers (OIDC)
        </CardTitle>
        {canManage && (
          <Button
            size="sm"
            className="bg-primary hover:bg-primary/90"
            onClick={openCreate}
          >
            <Plus className="h-4 w-4" />
            Create Provider
          </Button>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        {signInLink && (
          <div className="flex min-w-0 items-center gap-2 text-sm">
            <WithInfo
              label="Sign-in link"
              className="shrink-0"
              info={`${
                enabledCount === 1
                  ? "Takes people straight to the identity provider."
                  : "Lets people choose between the enabled providers."
              } Renaming the organization changes this link.`}
            >
              <span className="text-muted-foreground">Sign-in link</span>
            </WithInfo>
            <span className="truncate text-foreground">{signInLink}</span>
            <CopyButton
              value={signInLink}
              label="Copy sign-in link"
              toastMessage="Sign-in link copied to clipboard"
            />
          </div>
        )}
        <ResourceTable
          columns={[
            "Name",
            "Provider ID",
            "Client ID",
            "Configuration",
            "Status",
          ]}
          isLoading={isLoading}
          isEmpty={providers.length === 0}
          emptyMessage={
            canManage
              ? "No SSO providers configured. Add one to let members sign in with your identity provider."
              : "No SSO providers configured."
          }
          hasActions={canManage}
        >
          {providers.map((provider) => {
            const locked = !canSetAccess && oidcGivesAccess(provider);
            return (
              <TableRow key={provider.id}>
                <TableCell>
                  <span className="font-medium text-foreground">
                    {provider.name}
                  </span>
                </TableCell>
                <TableCell>
                  <div className="flex items-center gap-1">
                    <span className="text-foreground/80 font-mono text-sm max-w-48 truncate">
                      {provider.id}
                    </span>
                    <CopyButton
                      value={provider.id}
                      label={`Copy ${provider.name} provider ID`}
                      toastMessage="Provider ID copied to clipboard"
                    />
                  </div>
                </TableCell>
                <TableCell className="text-foreground/80 font-mono text-sm max-w-48 truncate">
                  {provider.clientID}
                </TableCell>
                <TableCell>
                  {provider.discoveryURL ? (
                    <Badge className="bg-info/10 text-info border-transparent">
                      Discovery
                    </Badge>
                  ) : (
                    <Badge className="bg-muted text-foreground/80 border-transparent">
                      Manual endpoints
                    </Badge>
                  )}
                </TableCell>
                <TableCell>
                  {provider.enabled ? (
                    <Badge className="bg-success/10 text-success border-transparent">
                      Enabled
                    </Badge>
                  ) : (
                    <Badge className="bg-muted text-foreground/80 border-transparent">
                      Disabled
                    </Badge>
                  )}
                </TableCell>
                {canManage && (
                  <TableCell className="text-right">
                    <div className="flex items-center justify-end gap-1">
                      <RowAction
                        icon={FlaskConical}
                        label={`Test ${provider.name} configuration`}
                        title="Test configuration"
                        onClick={() => handleTest(provider)}
                        busy={testPendingId === provider.id}
                      />
                      <RowAction
                        icon={Power}
                        label={
                          provider.enabled
                            ? `Disable ${provider.name}`
                            : `Enable ${provider.name}`
                        }
                        title={
                          locked
                            ? LOCKED
                            : provider.enabled
                              ? "Disable"
                              : "Enable"
                        }
                        disabled={locked}
                        onClick={() => handleToggleEnabled(provider)}
                        busy={togglePendingId === provider.id}
                      />
                      <RowAction
                        icon={Pencil}
                        label={`Edit ${provider.name}`}
                        title={locked ? LOCKED : "Edit"}
                        disabled={locked}
                        onClick={() => openEdit(provider)}
                      />
                      <RowAction
                        icon={Trash2}
                        label={`Delete ${provider.name}`}
                        title="Delete"
                        onClick={() => handleDelete(provider)}
                        busy={deleteProvider.isPending && deleteProvider.variables === provider.id}
                        destructive
                      />
                    </div>
                  </TableCell>
                )}
              </TableRow>
            );
          })}
        </ResourceTable>
      </CardContent>

      {canManage && (
        <OIDCProviderDialog
          orgId={orgId}
          open={dialogOpen}
          onOpenChange={setDialogOpen}
          provider={editTarget}
          canSetAccess={canSetAccess}
        />
      )}
    </Card>
  );
}
