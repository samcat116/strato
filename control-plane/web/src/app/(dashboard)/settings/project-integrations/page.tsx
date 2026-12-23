"use client";

import {
  RegistryCredentialsSection,
  ServiceAccountsSection,
} from "@/components/project-integrations";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { usePermissions } from "@/lib/hooks";
import { useProjectContext } from "@/providers";

export default function ProjectIntegrationsPage() {
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;
  const { permissions } = usePermissions(
    projectId
      ? [
          {
            key: "manageRegistrySecrets",
            action: "registrycredential:manage",
            node: { type: "project", id: projectId },
          },
          {
            key: "setPolicy",
            action: "iam:setPolicy",
            node: { type: "project", id: projectId },
          },
          {
            key: "createServiceAccount",
            action: "serviceaccount:create",
            node: { type: "project", id: projectId },
          },
        ]
      : []
  );

  if (!projectId) {
    return <ProjectRequiredState resource="Project integrations" />;
  }

  return (
    <PageShell>
      <PageHeader
        title="Project Integrations"
        description={`Machine identities and private registry access for ${currentProject.name}`}
      />
      {/* Keyed, so an open dialog never carries over to another project. */}
      <RegistryCredentialsSection
        key={`registry:${projectId}`}
        projectId={projectId}
        canManage={permissions.manageRegistrySecrets}
      />
      <ServiceAccountsSection
        key={`accounts:${projectId}`}
        projectId={projectId}
        canCreate={permissions.createServiceAccount}
        canManageAccess={permissions.setPolicy}
      />
    </PageShell>
  );
}
