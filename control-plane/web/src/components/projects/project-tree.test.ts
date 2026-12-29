import { describe, expect, it } from "vitest";

import type { Project } from "@/lib/api/projects";
import type { FolderNode, OrganizationNode } from "@/types/api";
import { buildProjectTree, projectTreeSearchText } from "./project-tree";

const project = (name: string, organizationalUnitId?: string): Project => ({
  id: name,
  name,
  description: "",
  path: "",
  organizationalUnitId,
  defaultEnvironment: "development",
  environments: ["development"],
});

const folder = (id: string, childOUs: FolderNode[] = []): FolderNode => ({
  id,
  name: id,
  description: "",
  path: "",
  depth: 0,
  childOUs,
  projects: [],
  quotas: [],
});

const organization = {
  organizationalUnits: [folder("sales"), folder("engineering", [folder("platform")])],
} as unknown as OrganizationNode;

const outline = (projects: Project[], tree: OrganizationNode | undefined = organization) =>
  buildProjectTree(projects, tree).map((row) => {
    const { name } = row.kind === "folder" ? row.folder : row.project;
    return `${"  ".repeat(row.ancestors.length)}${row.kind} ${name}`;
  });

describe("project tree", () => {
  it("lists folders before projects, each followed by what is in it", () => {
    expect(
      outline([
        project("website"),
        project("billing", "engineering"),
        project("storage", "platform"),
        project("agents", "platform"),
      ])
    ).toEqual([
      "folder engineering",
      "  folder platform",
      "    project agents",
      "    project storage",
      "  project billing",
      "folder sales",
      "project website",
    ]);
  });

  it("still lists a project whose folder is missing, and says so", () => {
    const projects = [project("hidden", "secret"), project("website")];
    const rows = buildProjectTree(projects, organization);

    expect(outline(projects).slice(-2)).toEqual(["project website", "project hidden"]);
    expect(rows.at(-1)).toMatchObject({ isMisplaced: true });
    expect(rows.at(-2)).toMatchObject({ isMisplaced: false });
    expect(buildProjectTree(projects, undefined)).toHaveLength(2);
  });

  it("finds a project by the folders above it", () => {
    const row = buildProjectTree([project("storage", "platform")], organization).find(
      ({ kind }) => kind === "project"
    )!;

    expect(projectTreeSearchText(row)).toContain("engineering / platform / storage");
  });
});
