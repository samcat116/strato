import { beforeEach, describe, expect, it, vi } from "vitest";
import { api } from "./client";
import { auditEventsApi } from "./audit-events";

vi.mock("./client", () => ({
  api: { get: vi.fn() },
}));

const get = vi.mocked(api.get);

describe("auditEventsApi.list", () => {
  beforeEach(() => get.mockReset());

  it("sends both resource predicates for a VM audit query", async () => {
    get.mockResolvedValueOnce({ events: [], total: 0, limit: 50, offset: 0 });

    await auditEventsApi.list({
      resourceType: "vms",
      resourceID: "7C265A66-B4DB-4EB1-82A7-91BF7FC30AE1",
    });

    expect(get).toHaveBeenCalledWith(
      "/api/audit-events",
      {
        resourceType: "vms",
        resourceID: "7C265A66-B4DB-4EB1-82A7-91BF7FC30AE1",
      },
      undefined
    );
  });
});

describe("auditEventsApi.listForOrganization", () => {
  beforeEach(() => get.mockReset());

  it("reads the organization's own trail, not the installation-wide one", async () => {
    get.mockResolvedValueOnce({ events: [], total: 0, limit: 50, offset: 0 });

    await auditEventsApi.listForOrganization("org-1", { eventType: "auth.login" });

    expect(get).toHaveBeenCalledWith(
      "/api/organizations/org-1/audit-events",
      { eventType: "auth.login" },
      undefined
    );
  });
});
