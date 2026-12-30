import { useQuery } from "@tanstack/react-query";
import { releaseApi } from "@/lib/api/release";

const HOUR = 60 * 60 * 1000;

/**
 * The running version and the newest release. System administrators only, so
 * callers pass whether the user is one. The control plane asks GitHub at most
 * every few hours, so asking again before an hour has passed gains nothing.
 */
export function useRelease(enabled: boolean) {
  return useQuery({
    queryKey: ["release"],
    queryFn: ({ signal }) => releaseApi.status(signal),
    enabled,
    staleTime: HOUR,
    refetchInterval: HOUR,
    retry: false,
  });
}
