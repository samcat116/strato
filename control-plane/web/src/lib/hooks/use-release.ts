import { useQuery } from "@tanstack/react-query";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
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

/** What an update does to each host. Follows the hosts that are looking. */
export function useReleaseHosts() {
  return useQuery({
    queryKey: ["release", "hosts"],
    queryFn: ({ signal }) => releaseApi.hosts(signal),
    refetchInterval: (query) =>
      query.state.data?.hosts.some((host) => host.state === "checking")
        ? 3000
        : false,
  });
}

export function useCheckReleaseHosts() {
  return useInvalidatingMutation(
    () => releaseApi.checkHosts(),
    () => [["release", "hosts"]],
  );
}
