import { afterEach, describe, expect, it, vi } from "vitest";
import { api } from "./client";
import { roleGrantsApi } from "./role-grants";

describe("roleGrantsApi", () => {
  afterEach(() => vi.restoreAllMocks());

  it("grants on the project or folder it was given", async () => {
    const post = vi.spyOn(api, "post").mockResolvedValue({ ceilings: [] });

    await roleGrantsApi.grantUser({ type: "project", id: "p" }, "ana@example.com", "r");
    await roleGrantsApi.grantGroup({ type: "folder", id: "f", organizationId: "o" }, "g", "r");

    expect(post.mock.calls).toEqual([
      ["/api/projects/p/members", { userEmail: "ana@example.com", role: "r" }],
      ["/api/organizations/o/ous/f/groups", { groupID: "g", role: "r" }],
    ]);
  });
});
