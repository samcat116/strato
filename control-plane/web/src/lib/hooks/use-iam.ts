import { useQuery } from "@tanstack/react-query";
import { iamApi } from "@/lib/api/iam";

export function useActionCatalog() {
  return useQuery({
    queryKey: ["iam-actions"],
    queryFn: ({ signal }) => iamApi.listActions(signal),
    select: (data) => data.services,
    // The catalog describes the software, not any deployment's policy, so it
    // never changes within a session.
    staleTime: Infinity,
  });
}
