import type { Network } from "@/types/api";

/** A network's subnets, IPv6 first. Every network has at least one. */
export function networkSubnets(network: Pick<Network, "subnet" | "subnet6">): string[] {
  return [network.subnet6, network.subnet].filter((subnet): subnet is string => !!subnet);
}

/** What a network is called where someone chooses one. */
export function networkLabel(network: Pick<Network, "name" | "subnet" | "subnet6">): string {
  return `${network.name} (${networkSubnets(network).join(", ")})`;
}
