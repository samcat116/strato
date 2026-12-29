"use client";

import Link from "next/link";

import { SpaceUsage } from "@/components/object-storage/space-usage";
import { Button } from "@/components/ui/button";
import { Card, CardAction, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { useVisibleSites } from "@/lib/hooks";
import { useObjectStorageSpaces } from "@/lib/hooks/use-object-storage";
import { formatMemory } from "@/lib/format-bytes";
import { useProjectContext } from "@/providers";

/** What a project has in its buckets. Hidden while it has no space for any. */
export function ProjectObjectStorageCard({ projectId }: { projectId: string }) {
  const { data: spaces = [] } = useObjectStorageSpaces(projectId);
  const { data: sites = [] } = useVisibleSites();
  const { switchProject } = useProjectContext();
  if (spaces.length === 0) return null;

  return (
    <Card>
      <CardHeader>
        <CardTitle info="Quotas count the reserved space, whether it is in use or not.">
          Object storage
        </CardTitle>
        <CardAction>
          <Button variant="outline" size="sm" asChild>
            {/* That page shows the project chosen in the sidebar, which may be another. */}
            <Link href="/storage/buckets" onClick={() => switchProject(projectId)}>
              View Buckets
            </Link>
          </Button>
        </CardAction>
      </CardHeader>
      <CardContent>
        <ResourceTable
          columns={[
            "Site",
            "In Use",
            { label: "Objects", align: "right" },
            { label: "Requests (24 h)", align: "right" },
            { label: "Uploaded (24 h)", align: "right" },
            { label: "Downloaded (24 h)", align: "right" },
          ]}
          isLoading={false}
          isEmpty={false}
          emptyMessage=""
          hasActions={false}
        >
          {spaces.map((space) => {
            const site = sites.find(({ id }) => id === space.siteId)?.name ?? space.siteId;
            const traffic = space.usage?.recentTraffic;
            return (
              <TableRow key={space.siteId}>
                <TableCell className="font-medium">{site}</TableCell>
                <TableCell>
                  <SpaceUsage space={space} label={site} />
                </TableCell>
                {[
                  space.usage?.objects.toLocaleString(),
                  traffic?.requests.toLocaleString(),
                  traffic && formatMemory(traffic.receivedBytes),
                  traffic && formatMemory(traffic.sentBytes),
                ].map((value, index) => (
                  <TableCell key={index} className="text-right tabular-nums">
                    {value ?? "—"}
                  </TableCell>
                ))}
              </TableRow>
            );
          })}
        </ResourceTable>
      </CardContent>
    </Card>
  );
}
