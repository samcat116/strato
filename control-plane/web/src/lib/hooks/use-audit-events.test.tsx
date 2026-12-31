import { renderHook, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { ReactNode } from "react";

import { api } from "@/lib/api/client";
import { useAuditEvents, type AuditScope } from "./use-audit-events";

const filters = { resourceType: "vms", resourceID: "7C265A66-B4DB-4EB1-82A7-91BF7FC30AE1" };

async function read(scope: AuditScope) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const wrapper = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={client}>{children}</QueryClientProvider>
  );
  const { result } = renderHook(() => useAuditEvents(scope, filters), { wrapper });
  await waitFor(() => expect(result.current.isSuccess).toBe(true));
}

describe("useAuditEvents", () => {
  beforeEach(() => {
    vi.spyOn(api, "get").mockResolvedValue({ events: [], total: 0, limit: 50, offset: 0 });
  });
  afterEach(() => vi.restoreAllMocks());

  it("narrows the installation's trail to an organization without needing a role in it", async () => {
    await read({ trail: "installation", organizationId: "org-1" });

    expect(api.get).toHaveBeenCalledExactlyOnceWith(
      "/api/audit-events",
      { ...filters, organizationID: "org-1" },
      expect.any(AbortSignal)
    );
  });

  it("reads an organization's own trail for its admins", async () => {
    await read({ trail: "organization", organizationId: "org-1" });

    expect(api.get).toHaveBeenCalledExactlyOnceWith(
      "/api/organizations/org-1/audit-events",
      filters,
      expect.any(AbortSignal)
    );
  });
});
