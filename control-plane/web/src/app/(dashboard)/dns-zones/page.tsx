"use client";

import { useState } from "react";
import { Plus } from "lucide-react";

import { DNSZoneFormDialog, DNSZoneTable } from "@/components/dns";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useResourceList,
} from "@/components/ui/resource-list-controls";
import type { DNSZone } from "@/lib/api/platform-services";
import { usePermissions } from "@/lib/hooks";
import {
  useDNSZones,
  useInvalidateDNS,
} from "@/lib/hooks/use-networking-services";
import { useProjectContext } from "@/providers";

const searchText = (zone: DNSZone) =>
  `${zone.name} ${zone.description ?? ""} ${zone.networks
    .map((network) => network.networkName)
    .join(" ")}`;

export default function DNSZonesPage() {
  const { currentProject, isLoading: projectsLoading } = useProjectContext();
  const projectId = currentProject?.id;
  const query = useDNSZones(projectId);
  const { data: zones = [], isLoading } = query;
  const invalidate = useInvalidateDNS();
  const [form, setForm] = useState<"create" | DNSZone | null>(null);
  const { permissions } = usePermissions(
    projectId
      ? [
          {
            key: "create",
            action: "dns:create",
            node: { type: "project", id: projectId },
          },
        ]
      : []
  );
  const list = useResourceList(zones, searchText);

  return (
    <PageShell>
      <PageHeader
        title="DNS Zones"
        description={
          currentProject
            ? `Private DNS for networks in ${currentProject.name}`
            : "Private DNS for your networks"
        }
        actions={
          permissions.create && (
            <Button onClick={() => setForm("create")}>
              <Plus />
              Create DNS Zone
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="DNS zones"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />

      <Card>
        <CardHeader>
          <CardTitle className="text-lg font-semibold">
            {projectsLoading
              ? "Loading project…"
              : currentProject
                ? `${currentProject.name} DNS Zones (${zones.length})`
                : "DNS Zones"}
          </CardTitle>
        </CardHeader>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="DNS zones" />
          ) : (
            <>
              <ResourceListControls label="DNS zones" {...list.controls} />
              <DNSZoneTable
                zones={list.pageItems}
                isLoading={isLoading || projectsLoading}
                onEdit={setForm}
                onDeleted={() => void invalidate()}
              />
            </>
          )}
        </CardContent>
      </Card>

      {form && currentProject && (
        <DNSZoneFormDialog
          zone={form === "create" ? undefined : form}
          projectId={currentProject.id}
          onClose={() => setForm(null)}
          onSaved={() => void invalidate()}
        />
      )}
    </PageShell>
  );
}
