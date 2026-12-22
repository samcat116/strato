import { describe, expect, it } from "vitest";
import { organizationRoleLabel } from "./seeded-roles";

describe("organizationRoleLabel", () => {
  it("never shows a role id", () => {
    expect(organizationRoleLabel("00000000-0000-0000-0000-000000000004")).toBe("Admin");
    expect(organizationRoleLabel("7C265A66-B4DB-4EB1-82A7-91BF7FC30AE1")).toBe("Custom role");
    expect(organizationRoleLabel(undefined)).toBe("Member");
  });
});
