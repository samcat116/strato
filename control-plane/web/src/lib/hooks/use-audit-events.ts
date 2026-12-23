import { keepPreviousData, useQuery } from "@tanstack/react-query";
import { auditEventsApi, type AuditEventFilters } from "@/lib/api/audit-events";
import { errorMessage } from "@/lib/errors";

/**
 * Which trail to read. System admins read the installation's and can narrow it
 * to one organization there. They don't need a role in that organization, so
 * don't send them to its own trail, which requires one.
 */
export type AuditScope =
  | { trail: "installation"; organizationId?: string }
  | { trail: "organization"; organizationId: string };

// The installation-wide trail is for system admins and an organization's for its
// admins. This hook doesn't check that: render its caller only for a viewer who
// holds the matching right, or the request comes back 403. keepPreviousData
// keeps the current page on screen while the next page/filter loads.
export function useAuditEvents(
  scope: AuditScope,
  filters: AuditEventFilters,
  enabled: boolean = true
) {
  return useQuery({
    queryKey: ["audit-events", scope, filters],
    queryFn: ({ signal }) =>
      scope.trail === "organization"
        ? auditEventsApi.listForOrganization(scope.organizationId, filters, signal)
        : auditEventsApi.list(
            { ...filters, organizationID: scope.organizationId },
            signal
          ),
    enabled,
    placeholderData: keepPreviousData,
  });
}

export function auditErrorMessage(error: unknown, fallback: string): string {
  return errorMessage(error, fallback, {
    forbidden: "You do not have permission to view this audit log.",
  });
}
