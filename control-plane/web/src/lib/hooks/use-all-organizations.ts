import { useQuery } from "@tanstack/react-query";
import { organizationsApi } from "@/lib/api/organizations";

/**
 * Every organization of the installation, whoever is in it. System
 * administrators only. The key starts like the one of the viewer's own
 * organizations, so that refreshing "organizations" refreshes both.
 */
export function useAllOrganizations(enabled = true) {
  return useQuery({
    queryKey: ["organizations", "all"],
    queryFn: ({ signal }) => organizationsApi.listAll(signal),
    enabled,
  });
}
