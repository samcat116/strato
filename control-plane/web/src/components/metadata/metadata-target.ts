import { api } from "@/lib/api/client";
import type { Bucket } from "@/lib/api/object-storage";
import { listAllPages } from "@/lib/api/pagination";
import type { DNSRecord, DNSZone, FloatingIP, LoadBalancer, ServiceAccount } from "@/lib/api/platform-services";
import type { Project } from "@/lib/api/projects";
import type { LabelPlace } from "@/lib/hooks/use-label-keys";
import type { Metadata } from "@/lib/metadata";
import type {
  Agent,
  FolderNode,
  Group,
  IAMNode,
  Image,
  Network,
  Organization,
  Sandbox,
  SandboxSnapshot,
  SecurityGroup,
  Site,
  UpdateSiteRequest,
  VM,
  VMSnapshot,
  Volume,
  VolumeSnapshot,
} from "@/types/api";

/** What the label editors need to know about a resource, whatever its type. */
export interface MetadataTarget {
  name: string;
  /** The type in running text, such as "load balancer". */
  noun: string;
  node: IAMNode;
  /** Whose labels to suggest: its project, or its organization if it has none. */
  place?: LabelPlace;
  /** What opens the editor. Labels take `label:manage` as well. */
  action: string;
  /** Whether labels take only `label:manage`, without `action`. */
  labelsAlone?: boolean;
  metadata: Metadata;
  /** Shown with the labels, when they do more than usual. */
  labelsNote?: string;
  /** Shown with the annotations, when something besides people reads them. */
  annotationsNote?: string;
  /** The queries that show it. */
  queryKeys: string[];
  load: () => Promise<Metadata>;
  save: (changes: Metadata) => Promise<unknown>;
}

/** A project as a node, once it is known which. */
export function projectNode(id: string | null | undefined): IAMNode | undefined {
  return id ? { type: "project", id } : undefined;
}

function organization(
  id: string | null | undefined,
  folderId?: string | null
): LabelPlace | undefined {
  return id ? { type: "organization", id, folderId: folderId ?? undefined } : undefined;
}

function target(
  resource: Metadata,
  options: Omit<MetadataTarget, "metadata" | "load" | "save"> & {
    path: string;
    method?: "put" | "patch";
  }
): MetadataTarget {
  const { path, method = "put", ...rest } = options;
  return {
    ...rest,
    metadata: { labels: resource.labels, annotations: resource.annotations },
    load: () => api.get<Metadata>(path),
    save: (changes) => api[method]<unknown>(path, changes),
  };
}

/** A snapshot can't be fetched by itself, so its labels are read from its list. */
function snapshotTarget<Snapshot extends Metadata & { id?: string; name: string }>(
  snapshot: Snapshot,
  options: Omit<Parameters<typeof target>[1], "path" | "name" | "noun"> & { list: string }
): MetadataTarget {
  const { list, ...rest } = options;
  return {
    ...target(snapshot, { ...rest, name: snapshot.name, noun: "snapshot", path: `${list}/${snapshot.id}` }),
    load: async () => {
      const current = (await listAllPages<Snapshot>(list)).find(({ id }) => id === snapshot.id);
      if (!current) throw new Error(`The snapshot '${snapshot.name}' no longer exists.`);
      return current;
    },
  };
}

export const metadataTargets = {
  vm: (vm: VM) =>
    target(vm, {
      name: vm.name,
      noun: "VM",
      place: projectNode(vm.projectId),
      node: { type: "virtual_machine", id: vm.id },
      action: "vm:update",
      path: `/api/vms/${vm.id}`,
      annotationsNote: "The guest can read them as instance tags.",
      queryKeys: ["vms"],
    }),
  vmSnapshot: (vmId: string) => (snapshot: VMSnapshot) =>
    snapshotTarget(snapshot, {
      place: projectNode(snapshot.projectId),
      node: { type: "vm_snapshot", id: snapshot.id },
      action: "vm:snapshot",
      list: `/api/vms/${vmId}/snapshots`,
      queryKeys: ["vms"],
    }),
  sandbox: (sandbox: Sandbox) =>
    target(sandbox, {
      name: sandbox.name,
      noun: "sandbox",
      place: projectNode(sandbox.projectId),
      node: { type: "sandbox", id: sandbox.id },
      action: "sandbox:update",
      path: `/api/sandboxes/${sandbox.id}`,
      queryKeys: ["sandboxes"],
    }),
  sandboxSnapshot: (sandboxId: string) => (snapshot: SandboxSnapshot) =>
    snapshotTarget(snapshot, {
      place: projectNode(snapshot.projectId),
      node: { type: "sandbox_snapshot", id: snapshot.id },
      action: "sandbox:snapshot",
      list: `/api/sandboxes/${sandboxId}/snapshots`,
      queryKeys: ["sandboxes"],
    }),
  image: (projectId: string) => (image: Image) =>
    target(image, {
      name: image.name,
      noun: "image",
      place: projectNode(projectId),
      node: { type: "image", id: image.id! },
      action: "image:update",
      path: `/api/projects/${projectId}/images/${image.id}`,
      queryKeys: ["images"],
    }),
  volume: (volume: Volume) =>
    target(volume, {
      name: volume.name,
      noun: "volume",
      place: projectNode(volume.projectId),
      node: { type: "volume", id: volume.id! },
      action: "volume:update",
      path: `/api/volumes/${volume.id}`,
      queryKeys: ["volumes"],
    }),
  volumeSnapshot: (snapshot: VolumeSnapshot) =>
    snapshotTarget(snapshot, {
      place: projectNode(snapshot.projectId),
      node: { type: "volume_snapshot", id: snapshot.id! },
      action: "volume:snapshot",
      list: `/api/volumes/${snapshot.volumeId}/snapshots`,
      queryKeys: ["volume-snapshots", "volumes"],
    }),
  network: (network: Network) =>
    target(network, {
      name: network.name,
      noun: "network",
      place: projectNode(network.projectId),
      node: { type: "network", id: network.id! },
      action: "network:update",
      path: `/api/networks/${network.id}`,
      queryKeys: ["networks"],
    }),
  floatingIP: (floatingIP: FloatingIP) =>
    target(floatingIP, {
      name: floatingIP.address,
      noun: "floating IP",
      place: projectNode(floatingIP.projectId),
      node: { type: "floating_ip", id: floatingIP.id },
      action: "floatingip:update",
      path: `/api/floating-ips/${floatingIP.id}`,
      queryKeys: ["floating-ips"],
    }),
  loadBalancer: (loadBalancer: LoadBalancer) =>
    target(loadBalancer, {
      name: loadBalancer.name,
      noun: "load balancer",
      place: projectNode(loadBalancer.projectId),
      node: { type: "load_balancer", id: loadBalancer.id },
      action: "loadbalancer:update",
      path: `/api/load-balancers/${loadBalancer.id}`,
      queryKeys: ["load-balancers"],
    }),
  bucket: (bucket: Bucket) =>
    target(bucket, {
      name: bucket.name,
      noun: "bucket",
      place: projectNode(bucket.projectId),
      node: { type: "bucket", id: bucket.id },
      action: "bucket:update",
      path: `/api/buckets/${bucket.id}`,
      queryKeys: ["buckets"],
    }),
  securityGroup: (group: SecurityGroup) =>
    target(group, {
      name: group.name,
      noun: "security group",
      place: projectNode(group.projectId),
      node: { type: "security_group", id: group.id },
      action: "securitygroup:update",
      path: `/api/security-groups/${group.id}`,
      queryKeys: ["security-groups"],
    }),
  group: (group: Group) =>
    target(group, {
      name: group.name,
      noun: "group",
      place: organization(group.organizationId),
      // Groups aren't places of their own, so its organization decides.
      node: { type: "organization", id: group.organizationId },
      action: "group:manage",
      labelsAlone: true,
      path: `/api/organizations/${group.organizationId}/groups/${group.id}`,
      labelsNote: "Everyone and everything in the group carries these, and policies can match on them.",
      queryKeys: ["organization-groups", "organization-members"],
    }),
  dnsZone: (zone: DNSZone) =>
    target(zone, {
      name: zone.name,
      noun: "DNS zone",
      place: projectNode(zone.projectId),
      node: { type: "dns_zone", id: zone.id },
      action: "dns:update",
      path: `/api/dns-zones/${zone.id}`,
      queryKeys: ["dns-zones"],
    }),
  dnsRecord: (zone: DNSZone) => (record: DNSRecord) =>
    target(record, {
      name: `${record.fqdn} ${record.type}`,
      noun: "DNS record",
      place: projectNode(zone.projectId),
      node: { type: "dns_record", id: record.id },
      action: "dns:update",
      path: `/api/dns-zones/${zone.id}/records/${record.id}`,
      queryKeys: ["dns-records"],
    }),
  serviceAccount: (account: ServiceAccount) =>
    target(account, {
      name: account.name,
      noun: "service account",
      place: projectNode(account.projectId),
      node: { type: "service_account", id: account.id },
      action: "serviceaccount:update",
      path: `/api/service-accounts/${account.id}`,
      method: "patch",
      queryKeys: ["service-accounts", "workload-identities"],
    }),
  agent: (agent: Agent) =>
    target(agent, {
      name: agent.name,
      noun: "agent",
      place: organization(agent.organizationId),
      node: { type: "agent", id: agent.id },
      action: "agent:manage",
      path: `/api/agents/${agent.id}`,
      method: "patch",
      queryKeys: ["agents"],
    }),
  site: (site: Site): MetadataTarget => ({
    ...target(site, {
      name: site.name,
      noun: "site",
      place: organization(site.organizationId),
      node: { type: "site", id: site.id },
      action: "site:manage",
      path: `/api/sites/${site.id}`,
      queryKeys: ["sites"],
    }),
    // A site's update clears the details it leaves out, so send them along.
    save: async (changes) => {
      const current = await api.get<Site>(`/api/sites/${site.id}`);
      const details: UpdateSiteRequest = {
        description: current.description,
        regionCode: current.regionCode,
        locationLabel: current.locationLabel,
        latitude: current.latitude,
        longitude: current.longitude,
        networkControllerAgentId: current.networkControllerAgentId,
        ...changes,
      };
      return api.put<Site>(`/api/sites/${site.id}`, details);
    },
  }),
  project: ({ id, name, ...metadata }: Project) =>
    target(metadata, {
      name,
      noun: "project",
      place: projectNode(id),
      node: { type: "project", id: id! },
      action: "project:update",
      path: `/api/projects/${id}`,
      queryKeys: ["projects"],
    }),
  folder: (organizationId: string) => (folder: FolderNode) =>
    target(folder, {
      name: folder.name,
      noun: "folder",
      place: organization(organizationId, folder.id),
      node: { type: "organizational_unit", id: folder.id },
      action: "folder:update",
      path: `/api/organizations/${organizationId}/ous/${folder.id}`,
      queryKeys: ["folders", "hierarchy"],
    }),
  organization: ({ id, name, ...metadata }: Organization) =>
    target(metadata, {
      name,
      noun: "organization",
      place: organization(id),
      node: { type: "organization", id },
      action: "org:update",
      path: `/api/organizations/${id}`,
      queryKeys: ["organizations", "organization"],
    }),
};
