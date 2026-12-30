import { keepPreviousData, useQuery } from "@tanstack/react-query";
import {
  workloadRegistrationsApi,
  type WorkloadRegistrationFilters,
} from "@/lib/api/platform-services";

export function useWorkloadRegistrations(enabled = true) {
  return useQuery({
    enabled,
    queryKey: ["workload-registrations"],
    queryFn: ({ signal }) => workloadRegistrationsApi.list(signal),
  });
}

/** One page, searched and filtered by the server: there is a registration for every machine. */
export function useWorkloadRegistrationPage(
  filters: WorkloadRegistrationFilters,
  page: number,
  pageSize: number
) {
  const paging = { limit: pageSize, offset: (page - 1) * pageSize };
  return useQuery({
    queryKey: ["workload-registrations", "page", filters, paging],
    queryFn: ({ signal }) => workloadRegistrationsApi.page(filters, paging, signal),
    placeholderData: keepPreviousData,
  });
}
