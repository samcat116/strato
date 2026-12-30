import { flattenFolders, type FolderRow } from "@/components/folders";
import type { Project } from "@/lib/api/projects";
import type { Metadata } from "@/lib/metadata";
import type { FolderNode, OrganizationNode } from "@/types/api";

export interface ProjectRow extends Metadata {
  kind: "project";
  project: Project;
  /** The folders above this project, outermost first. */
  ancestors: FolderNode[];
  /** Its folder can't be shown, because the viewer can't read it or it hasn't loaded. */
  isMisplaced: boolean;
}

export type ProjectTreeRow = (FolderRow & { kind: "folder" }) | ProjectRow;

export const rowId = (row: ProjectTreeRow) =>
  row.kind === "folder" ? row.folder.id : row.project.id;

/**
 * Every folder and project in tree order. In each place, folders come before
 * projects, and each folder is directly followed by what is in it. Projects
 * whose folder is missing from the tree come last.
 */
export function buildProjectTree(
  projects: Project[],
  organization: OrganizationNode | undefined
): ProjectTreeRow[] {
  const folders = flattenFolders(organization);
  const known = new Set(folders.map(({ folder }) => folder.id));
  const byName = [...projects].sort((left, right) => left.name.localeCompare(right.name));

  const contents = (parentId?: string, ancestors: FolderNode[] = []): ProjectTreeRow[] => [
    ...folders
      .filter((row) => row.ancestors.at(-1)?.id === parentId)
      .flatMap((row) => [
        { ...row, kind: "folder" as const },
        ...contents(row.folder.id, [...row.ancestors, row.folder]),
      ]),
    ...byName
      .filter(({ organizationalUnitId }) => (organizationalUnitId ?? undefined) === parentId)
      .map((project) => projectRow(project, ancestors)),
  ];
  return [
    ...contents(),
    ...byName
      .filter(({ organizationalUnitId: id }) => id && !known.has(id))
      .map((project) => ({ ...projectRow(project, []), isMisplaced: true })),
  ];
}

function projectRow(project: Project, ancestors: FolderNode[]): ProjectRow {
  const { labels, annotations } = project;
  return { kind: "project", project, labels, annotations, ancestors, isMisplaced: false };
}

/** What a search looks at. The path finds everything inside a folder too. */
export function projectTreeSearchText(row: ProjectTreeRow): string {
  const { name, description } = row.kind === "folder" ? row.folder : row.project;
  return [...row.ancestors.map((folder) => folder.name), name, description].join(" / ");
}
