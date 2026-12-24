import type {
  FloatingIP,
  FloatingIPPool,
  LoadBalancer,
} from "@/lib/api/platform-services";
import type { Network } from "@/types/api";

/**
 * The load balancers that the server lets `address` attach to: on a network
 * with external access, at the pool's site, and without a floating IP. One
 * whose network or pool isn't loaded is kept, because the server decides.
 */
export function attachableLoadBalancers(
  address: FloatingIP,
  {
    loadBalancers,
    networks,
    pools,
    floatingIPs,
  }: {
    loadBalancers: LoadBalancer[];
    networks: Network[];
    pools: FloatingIPPool[];
    floatingIPs: FloatingIP[];
  }
): LoadBalancer[] {
  const siteId = pools.find((pool) => pool.id === address.poolId)?.siteId;
  const taken = new Set(floatingIPs.map((item) => item.loadBalancerId));
  return loadBalancers.filter((loadBalancer) => {
    if (taken.has(loadBalancer.id)) return false;
    const network = networks.find(
      (item) => item.id === loadBalancer.logicalNetworkId
    );
    if (!network) return true;
    return network.externalAccess && (!siteId || network.siteId === siteId);
  });
}
