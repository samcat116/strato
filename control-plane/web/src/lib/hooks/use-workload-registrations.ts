import { useQuery } from "@tanstack/react-query";
import { workloadRegistrationsApi } from "@/lib/api/platform-services";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

const registrationKeys = () => [
  ["workload-registrations"],
  ["workload-identity"],
];

export function useWorkloadRegistrations() {
  return useQuery({
    queryKey: ["workload-registrations"],
    queryFn: ({ signal }) => workloadRegistrationsApi.list(signal),
  });
}

export function useCreateWorkloadRegistration() {
  return useInvalidatingMutation(
    workloadRegistrationsApi.create,
    registrationKeys
  );
}

export function useDeleteWorkloadRegistration() {
  return useInvalidatingMutation(
    workloadRegistrationsApi.delete,
    registrationKeys
  );
}
