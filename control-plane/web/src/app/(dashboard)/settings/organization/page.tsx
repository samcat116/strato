"use client";

import { errorMessage } from "@/lib/errors";

import { Suspense, useState, useEffect } from "react";
import { useSearchParams } from "next/navigation";
import { useQuery } from "@tanstack/react-query";
import { Loader2, Save } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { CopyButton } from "@/components/ui/copy-button";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { Skeleton } from "@/components/ui/skeleton";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected, PageLoading } from "@/components/ui/page-states";
import { organizationsApi } from "@/lib/api/organizations";
import { usePermissions } from "@/lib/hooks";
import { OrgIntegrationAccess } from "@/components/layout/org-integration-access";
import { LabelLocksCard, MetadataCard, metadataTargets } from "@/components/metadata";
import { DeleteOrganizationCard } from "@/components/organizations/delete-organization-card";
import { PlaceAccess } from "@/components/policies";
import { SCIMTokensSection } from "@/components/scim-tokens";
import { OIDCProvidersSection } from "@/components/oidc-providers";
import { SSFStreamsSection } from "@/components/ssf-streams";
import { useOrganization } from "@/providers";
import { toast } from "sonner";

export default function OrganizationSettingsPage() {
  return (
    <Suspense fallback={<Skeleton className="h-96 w-full bg-muted" />}>
      <OrganizationSettingsContent />
    </Suspense>
  );
}

function OrganizationSettingsContent() {
  const searchParams = useSearchParams();
  const idParam = searchParams.get("id");
  const { currentOrg } = useOrganization();

  // Use URL param if provided, otherwise use current org
  const id = idParam || currentOrg?.id || "";

  const [isLoading, setIsLoading] = useState(false);
  const [formData, setFormData] = useState({
    name: "",
    description: "",
  });

  const {
    data: org,
    isLoading: isOrgLoading,
    refetch,
  } = useQuery({
    queryKey: ["organization", id],
    queryFn: ({ signal }) => organizationsApi.get(id, signal),
    enabled: !!id,
  });

  // Permission-driven gating (IAM can-i checks) rather than a hardcoded role string.
  const { permissions } = usePermissions(
    id
      ? [
          {
            key: "manage_sign_in",
            action: "org:manageSignIn",
            node: { type: "organization", id },
          },
          {
            key: "delete_org",
            action: "org:delete",
            node: { type: "organization", id },
          },
        ]
      : []
  );

  // Set form data when org loads
  useEffect(() => {
    if (org) {
      setFormData({
        name: org.name,
        description: org.description || "",
      });
    }
  }, [org]);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!formData.name.trim()) {
      toast.error("Organization name is required");
      return;
    }

    setIsLoading(true);
    try {
      await organizationsApi.update(id, {
        name: formData.name,
        description: formData.description || undefined,
      });
      toast.success("Organization updated successfully");
      refetch();
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to update organization")
      );
    } finally {
      setIsLoading(false);
    }
  };

  if (!id) return <NoOrganizationSelected />;
  if (isOrgLoading) return <PageLoading />;

  return (
    <PageShell>
      <PageHeader
        title="Organization"
        description={org ? `Configuration of ${org.name}` : undefined}
      />

      {/* Tabs */}
      <Tabs defaultValue="general" className="space-y-6">
        <TabsList className="bg-card border-border">
          <TabsTrigger value="general" className="data-[state=active]:bg-muted">
            General
          </TabsTrigger>
          <TabsTrigger value="access" className="data-[state=active]:bg-muted">
            Access
          </TabsTrigger>
          <TabsTrigger value="oidc" className="data-[state=active]:bg-muted">
            OIDC
          </TabsTrigger>
          <TabsTrigger value="scim" className="data-[state=active]:bg-muted">
            SCIM
          </TabsTrigger>
          <TabsTrigger value="ssf" className="data-[state=active]:bg-muted">
            SSF
          </TabsTrigger>
        </TabsList>

        {/* General Tab */}
        <TabsContent value="general" className="space-y-6">
          <Card className="bg-card border-border">
            <CardHeader>
              <CardTitle className="text-lg font-semibold text-foreground">
                Organization Information
              </CardTitle>
            </CardHeader>
            <CardContent>
              <form onSubmit={handleSubmit} className="max-w-2xl space-y-4">
                <div className="space-y-2">
                  <Label htmlFor="name" className="text-foreground">
                    Organization Name
                  </Label>
                  <Input
                    id="name"
                    value={formData.name}
                    onChange={(e) =>
                      setFormData({ ...formData, name: e.target.value })
                    }
                    className="bg-background border-border text-foreground"
                    disabled={isLoading}
                  />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="description" className="text-foreground">
                    Description
                  </Label>
                  <Input
                    id="description"
                    value={formData.description}
                    onChange={(e) =>
                      setFormData({ ...formData, description: e.target.value })
                    }
                    className="bg-background border-border text-foreground"
                    placeholder="A brief description of your organization"
                    disabled={isLoading}
                  />
                </div>
                <div className="space-y-2">
                  <Label className="text-foreground">Organization ID</Label>
                  <div className="flex items-center gap-2">
                    <Input
                      value={id}
                      className="bg-muted/50 font-mono text-muted-foreground"
                      disabled
                    />
                    <CopyButton
                      value={id}
                      label="Copy organization ID"
                      toastMessage="Organization ID copied to clipboard"
                      variant="outline"
                    />
                  </div>
                </div>
                <Button
                  type="submit"
                  className="bg-primary hover:bg-primary/90"
                  disabled={isLoading}
                >
                  {isLoading ? (
                    <>
                      <Loader2 className="h-4 w-4 animate-spin" />
                      Saving...
                    </>
                  ) : (
                    <>
                      <Save className="h-4 w-4" />
                      Save Changes
                    </>
                  )}
                </Button>
              </form>
            </CardContent>
          </Card>
          {org && <MetadataCard target={metadataTargets.organization(org)} />}
          <LabelLocksCard key={id} organizationId={id} />
          {org && permissions.delete_org && (
            <DeleteOrganizationCard organization={org} />
          )}
        </TabsContent>

        {/* OIDC Tab */}
        <TabsContent value="access">
          <PlaceAccess type="organization" id={id} />
        </TabsContent>

        <TabsContent value="oidc">
          <OIDCProvidersSection
            orgId={id}
            orgName={org?.name}
            canManage={permissions.manage_sign_in ?? false}
          />
        </TabsContent>

        {/* SCIM Tab */}
        <TabsContent value="scim">
          <OrgIntegrationAccess orgId={id} service="scim" resource="SCIM tokens">
            {({ canManage }) => (
              <SCIMTokensSection orgId={id} canManage={canManage} />
            )}
          </OrgIntegrationAccess>
        </TabsContent>

        {/* SSF Tab */}
        <TabsContent value="ssf">
          <OrgIntegrationAccess
            orgId={id}
            service="ssf"
            resource="Shared Signals streams"
          >
            {({ canManage }) => (
              <SSFStreamsSection orgId={id} canManage={canManage} />
            )}
          </OrgIntegrationAccess>
        </TabsContent>
      </Tabs>
    </PageShell>
  );
}
