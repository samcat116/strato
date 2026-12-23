import { renderHook, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { ReactNode } from "react";

import { auditEventsApi } from "@/lib/api/audit-events";
import { useAuditEvents, type AuditScope } from "./use-audit-events";

const page = { events: [], total: 0, limit: 50, offset: 0 };
const filters = { eventType: "auth.login" };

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
    vi.spyOn(auditEventsApi, "list").mockResolvedValue(page);
    vi.spyOn(auditEventsApi, "listForOrganization").mockResolvedValue(page);
  });
  afterEach(() => vi.restoreAllMocks());

  it("narrows the installation's trail to an organization without needing a role in it", async () => {
    await read({ trail: "installation", organizationId: "org-1" });

    expect(auditEventsApi.list).toHaveBeenCalledWith(
      { ...filters, organizationID: "org-1" },
      expect.any(AbortSignal)
    );
    expect(auditEventsApi.listForOrganization).not.toHaveBeenCalled();
  });

  it("reads an organization's own trail for its admins", async () => {
    await read({ trail: "organization", organizationId: "org-1" });

    expect(auditEventsApi.listForOrganization).toHaveBeenCalledWith(
      "org-1",
      filters,
      expect.any(AbortSignal)
    );
    expect(auditEventsApi.list).not.toHaveBeenCalled();
  });
});
