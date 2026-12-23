import { useQuery, useQueryClient } from "@tanstack/react-query";
import {
  dnsApi,
  floatingIPsApi,
  loadBalancersApi,
} from "@/lib/api/platform-services";

export function useLoadBalancers(projectId: string | undefined) {
  return useQuery({
    queryKey: ["load-balancers", { projectId }],
    queryFn: ({ signal }) => loadBalancersApi.list(projectId!, signal),
    enabled: !!projectId,
    // Backend health and realization state change without a user action.
    refetchInterval: 10_000,
  });
}

export function useInvalidateLoadBalancers() {
  const queryClient = useQueryClient();
  return () => queryClient.invalidateQueries({ queryKey: ["load-balancers"] });
}

export function useFloatingIPs(projectId: string | undefined) {
  return useQuery({
    queryKey: ["floating-ips", { projectId }],
    queryFn: ({ signal }) => floatingIPsApi.list(projectId!, signal),
    enabled: !!projectId,
  });
}

export function useFloatingIPPools() {
  return useQuery({
    queryKey: ["floating-ip-pools"],
    queryFn: ({ signal }) => floatingIPsApi.listPools(signal),
  });
}

export function useInvalidateFloatingIPs() {
  const queryClient = useQueryClient();
  return () =>
    Promise.all([
      queryClient.invalidateQueries({ queryKey: ["floating-ip-pools"] }),
      queryClient.invalidateQueries({ queryKey: ["floating-ips"] }),
    ]);
}

export function useDNSZones(projectId: string | undefined) {
  return useQuery({
    queryKey: ["dns-zones", { projectId }],
    queryFn: ({ signal }) => dnsApi.listZones(projectId!, signal),
    enabled: !!projectId,
  });
}

export function useDNSZone(zoneId: string) {
  return useQuery({
    queryKey: ["dns-zones", "detail", zoneId],
    queryFn: ({ signal }) => dnsApi.getZone(zoneId, signal),
  });
}

export function useDNSRecords(zoneId: string) {
  return useQuery({
    queryKey: ["dns-records", { zoneId }],
    queryFn: ({ signal }) => dnsApi.listRecords(zoneId, signal),
  });
}

/** What resolvers serve for the zone, including records derived from VMs. */
export function useDNSRecordSet(zoneId: string) {
  return useQuery({
    queryKey: ["dns-record-set", { zoneId }],
    queryFn: ({ signal }) => dnsApi.recordSet(zoneId, signal),
  });
}

export function useInvalidateDNS() {
  const queryClient = useQueryClient();
  return () =>
    Promise.all(
      ["dns-zones", "dns-records", "dns-record-set", "networks"].map((key) =>
        queryClient.invalidateQueries({ queryKey: [key] })
      )
    );
}
