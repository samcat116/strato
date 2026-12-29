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
import { Card, CardContent } from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useLabeledResourceList,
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
  const list = useLabeledResourceList(rows, searchText);
  const [dialog, setDialog] = useState<OpenDialog | null>(null);

  // A role on a folder is enough to change it. Taking it out of the place it
  // is in changes that place too, so a move also needs the parent.
  const parentIds = new Set(
    list.pageItems.flatMap(({ ancestors }) => ancestors.at(-1)?.id ?? [])
  );
  for (const { folder } of list.pageItems) parentIds.delete(folder.id);
  const { permissions } = usePermissions(
    orgId
      ? [
          ...(["create", "update"] as const).map((action) => ({
            key: action,
            action: `folder:${action}`,
            node: { type: "organization" as const, id: orgId },
          })),
          ...FOLDER_ACTIONS.flatMap((action) =>
            list.pageItems.map(({ folder }) => ({
              key: `${action}:${folder.id}`,
              action: `folder:${action}`,
              node: { type: "organizational_unit" as const, id: folder.id },
            }))
          ),
          ...[...parentIds].map((id) => ({
            key: `update:${id}`,
            action: "folder:update",
            node: { type: "organizational_unit" as const, id },
          })),
        ]
      : []
  );
  const can = (action: (typeof FOLDER_ACTIONS)[number], folderId: string) =>
    !!permissions[`${action}:${folderId}`];
  const canTakeOut = ({ folder, ancestors }: FolderRow) => {
    // A parent the viewer can't read is missing from the tree.
    if (ancestors.length < folder.depth) return false;
    const parent = ancestors.at(-1);
    return parent ? can("update", parent.id) : !!permissions.update;
  };

  if (!currentOrg) return <NoOrganizationSelected />;

  return (
    <PageShell>
      <PageHeader
        title="Folders"
        info={`Group the projects in ${currentOrg.name}, and grant access to them together`}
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
        <CardContent>
          <ResourceListControls label="folders" {...list.controls} />
          <FolderTable
            organizationId={currentOrg.id}
            rows={list.pageItems}
            allRows={list.filteredItems}
            isLoading={query.isLoading}
            isSearching={
              list.controls.query.trim().length > 0 ||
              list.controls.metadataFilter.filters.length > 0
            }
            permissionsFor={(row) => ({
              canCreate: can("create", row.folder.id),
              canUpdate: can("update", row.folder.id),
              canMove: can("update", row.folder.id) && canTakeOut(row),
              canDelete: can("delete", row.folder.id),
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
