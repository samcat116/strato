import { useQuery } from "@tanstack/react-query";
import { workloadRegistrationsApi } from "@/lib/api/platform-services";

export function useWorkloadRegistrations(enabled = true) {
  return useQuery({
    enabled,
    queryKey: ["workload-registrations"],
    queryFn: ({ signal }) => workloadRegistrationsApi.list(signal),
  });
}
