import type { Metadata } from "@/lib/metadata";
import type { FolderNode, OrganizationNode } from "@/types/api";

export interface FolderRow extends Metadata {
  folder: FolderNode;
  /** The folders above this one, outermost first. */
  ancestors: FolderNode[];
  /** "Engineering / Platform", from the top level down to this folder. */
  path: string;
}

function byName(left: { name: string }, right: { name: string }) {
  return left.name.localeCompare(right.name);
}

/** Every folder in tree order: each one directly followed by what is in it. */
export function flattenFolders(
  organization: OrganizationNode | undefined
): FolderRow[] {
  const rows: FolderRow[] = [];
  const visit = (folders: FolderNode[], ancestors: FolderNode[]) => {
    for (const folder of [...folders].sort(byName)) {
      const lineage = [...ancestors, folder];
      rows.push({
        folder,
        labels: folder.labels,
        annotations: folder.annotations,
        ancestors,
        path: lineage.map((item) => item.name).join(" / "),
      });
      visit(folder.childOUs, lineage);
    }
  };
  visit(organization?.organizationalUnits ?? [], []);
  return rows;
}

/** Where a folder can move: anywhere except into itself or its own subfolders. */
export function moveDestinations(
  rows: FolderRow[],
  folderId: string
): FolderRow[] {
  return rows.filter(
    (row) =>
      row.folder.id !== folderId &&
      !row.ancestors.some((ancestor) => ancestor.id === folderId)
  );
}

function count(amount: number, noun: string): string {
  return `${amount} ${noun}${amount === 1 ? "" : "s"}`;
}

/**
 * What the viewer can see directly inside a folder, or null when that is
 * nothing. The tree leaves out what they can't read, so null doesn't mean empty.
 */
export function folderContents(folder: FolderNode): string | null {
  const parts = [
    folder.childOUs.length > 0 && count(folder.childOUs.length, "folder"),
    folder.projects.length > 0 && count(folder.projects.length, "project"),
  ].filter(Boolean);
  return parts.length > 0 ? parts.join(", ") : null;
}
