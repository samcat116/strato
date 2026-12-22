import { describe, expect, it } from "vitest";
import type { FolderNode, OrganizationNode } from "@/types/api";
import { flattenFolders, folderContents, moveDestinations } from "./folder-tree";

function folder(id: string, childOUs: FolderNode[] = []): FolderNode {
  return {
    id,
    name: id,
    description: "",
    path: "",
    depth: 0,
    childOUs,
    projects: [],
    quotas: [],
  };
}

const organization = {
  organizationalUnits: [
    folder("sales"),
    folder("engineering", [folder("platform", [folder("storage")]), folder("apps")]),
  ],
} as unknown as OrganizationNode;

const ids = (rows: { folder: FolderNode }[]) => rows.map((row) => row.folder.id);

describe("folder tree", () => {
  it("lists each folder followed by what is inside it, by name", () => {
    const rows = flattenFolders(organization);

    expect(ids(rows)).toEqual(["engineering", "apps", "platform", "storage", "sales"]);
    expect(rows[3].path).toBe("engineering / platform / storage");
  });

  it("does not offer to move a folder into itself or anything below it", () => {
    const rows = flattenFolders(organization);

    expect(ids(moveDestinations(rows, "engineering"))).toEqual(["sales"]);
    expect(ids(moveDestinations(rows, "platform"))).toEqual(["engineering", "apps", "sales"]);
  });

  it("describes direct contents only", () => {
    expect(folderContents(folder("a", [folder("b", [folder("c")])]))).toBe("1 folder");
    expect(folderContents(folder("empty"))).toBeNull();
  });
});
