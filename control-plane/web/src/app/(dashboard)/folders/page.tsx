"use client";

import { useMemo, useState } from "react";
import { Plus } from "lucide-react";

import {
  FolderFormDialog,
  FolderTable,
  MoveFolderDialog,
  flattenFolders,
  type FolderRow,
} from "@/components/folders";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useResourceList,
} from "@/components/ui/resource-list-controls";
import { useHierarchy, usePermissions } from "@/lib/hooks";
import { useOrganization } from "@/providers";
import type { FolderNode } from "@/types/api";

const FOLDER_ACTIONS = ["create", "update", "delete"] as const;

const searchText = (row: FolderRow) => `${row.path} ${row.folder.description}`;

type OpenDialog =
  | { kind: "create"; parentId?: string }
  | { kind: "edit"; folder: FolderNode }
  | { kind: "move"; row: FolderRow };

export default function FoldersPage() {
  const { currentOrg } = useOrganization();
  const orgId = currentOrg?.id;
  const query = useHierarchy(orgId);
  const organization = query.data?.organization;
  const rows = useMemo(() => flattenFolders(organization), [organization]);
  const list = useResourceList(rows, searchText);
  const [dialog, setDialog] = useState<OpenDialog | null>(null);

  // The API decides every folder change twice: on the organization, and on the
  // folder itself.
  const { permissions } = usePermissions(
    orgId
      ? FOLDER_ACTIONS.flatMap((action) => [
          {
            key: action,
            action: `folder:${action}`,
            node: { type: "organization" as const, id: orgId },
          },
          ...list.pageItems.map(({ folder }) => ({
            key: `${action}:${folder.id}`,
            action: `folder:${action}`,
            node: { type: "organizational_unit" as const, id: folder.id },
          })),
        ])
      : []
  );
  const can = (action: (typeof FOLDER_ACTIONS)[number], folderId: string) =>
    !!permissions[action] && !!permissions[`${action}:${folderId}`];

  if (!currentOrg) return <NoOrganizationSelected />;

  return (
    <PageShell>
      <PageHeader
        title="Folders"
        description={`Group the projects in ${currentOrg.name}, and grant access to them together`}
        actions={
          permissions.create && (
            <Button onClick={() => setDialog({ kind: "create" })}>
              <Plus />
              Create Folder
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="folders"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />

      <Card>
        <CardHeader>
          <CardTitle className="text-lg font-semibold">
            {currentOrg.name} Folders ({rows.length})
          </CardTitle>
        </CardHeader>
        <CardContent>
          <ResourceListControls label="folders" {...list.controls} />
          <FolderTable
            organizationId={currentOrg.id}
            rows={list.pageItems}
            isLoading={query.isLoading}
            isSearching={list.controls.query.trim().length > 0}
            permissionsFor={(folder) => ({
              canCreate: can("create", folder.id),
              canUpdate: can("update", folder.id),
              canDelete: can("delete", folder.id),
            })}
            onCreateIn={(folder) =>
              setDialog({ kind: "create", parentId: folder.id })
            }
            onEdit={(folder) => setDialog({ kind: "edit", folder })}
            onMove={(row) => setDialog({ kind: "move", row })}
          />
        </CardContent>
      </Card>

      {dialog?.kind === "move" ? (
        <MoveFolderDialog
          organizationId={currentOrg.id}
          organizationName={currentOrg.name}
          row={dialog.row}
          rows={rows}
          onClose={() => setDialog(null)}
        />
      ) : (
        dialog && (
          <FolderFormDialog
            organizationId={currentOrg.id}
            organizationName={currentOrg.name}
            folder={dialog.kind === "edit" ? dialog.folder : undefined}
            parents={rows}
            initialParentId={
              dialog.kind === "create" ? dialog.parentId : undefined
            }
            onClose={() => setDialog(null)}
          />
        )
      )}
    </PageShell>
  );
}
