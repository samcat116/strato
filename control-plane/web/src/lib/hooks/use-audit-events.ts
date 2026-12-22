import { keepPreviousData, useQuery } from "@tanstack/react-query";
import { auditEventsApi, type AuditEventFilters } from "@/lib/api/audit-events";
import { errorMessage } from "@/lib/errors";

/** Whose trail to read: the whole installation's, or one organization's. */
export type AuditScope = { organizationId?: string };

// The installation-wide trail is for system admins and an organization's for its
// admins. This hook doesn't check that: render its caller only for a viewer who
// holds the matching right, or the request comes back 403. keepPreviousData
// keeps the current page on screen while the next page/filter loads.
export function useAuditEvents(
  { organizationId }: AuditScope,
  filters: AuditEventFilters,
  enabled: boolean = true
) {
  return useQuery({
    queryKey: ["audit-events", organizationId ?? "all", filters],
    queryFn: ({ signal }) =>
      organizationId
        ? auditEventsApi.listForOrganization(organizationId, filters, signal)
        : auditEventsApi.list(filters, signal),
    enabled,
    placeholderData: keepPreviousData,
  });
}

export function auditErrorMessage(error: unknown, fallback: string): string {
  return errorMessage(error, fallback, {
    forbidden: "You do not have permission to view this audit log.",
  });
}
