import { flattenFolders } from "@/components/folders/folder-tree";
import { agentsApi } from "@/lib/api/agents";
import { hierarchyApi } from "@/lib/api/hierarchy";
import { imagesApi } from "@/lib/api/images";
import { networksApi } from "@/lib/api/networks";
import {
  dnsApi,
  floatingIPsApi,
  loadBalancersApi,
  serviceAccountsApi,
} from "@/lib/api/platform-services";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { securityGroupsApi } from "@/lib/api/security-groups";
import { sitesApi } from "@/lib/api/sites";
import { vmsApi } from "@/lib/api/vms";
import { volumesApi } from "@/lib/api/volumes";
import type { IAMNodeType, OrganizationNode } from "@/types/api";

/** What the UI calls each kind of resource an IAM policy can refer to. */
export const NODE_TYPE_LABELS: Record<IAMNodeType, string> = {
  organization: "Organization",
  organizational_unit: "Folder",
  project: "Project",
  virtual_machine: "Virtual machine",
  sandbox: "Sandbox",
  image: "Image",
  network: "Network",
  floating_ip: "Floating IP",
  load_balancer: "Load balancer",
  security_group: "Security group",
  dns_zone: "DNS zone",
  dns_record: "DNS record",
  volume: "Volume",
  volume_snapshot: "Volume snapshot",
  sandbox_snapshot: "Sandbox snapshot",
  site: "Site",
  agent: "Agent",
  service_account: "Service account",
};

export function nodeTypeLabel(type: string): string {
  return NODE_TYPE_LABELS[type as IAMNodeType] ?? type;
}

export interface NodeOption {
  id: string;
  name: string;
}

interface NodeScope {
  organizationId: string;
  projectId: string;
}

type NodeLister = (
  scope: NodeScope,
  signal?: AbortSignal
) => Promise<{ id?: string; name?: string; address?: string }[]>;

/** The organization's folders and projects, named by their place in the tree. */
export function hierarchyOptions(organization: OrganizationNode): {
  organization: NodeOption[];
  organizational_unit: NodeOption[];
  project: NodeOption[];
} {
  const folders = flattenFolders(organization);
  return {
    organization: [{ id: organization.id, name: organization.name }],
    organizational_unit: folders.map(({ folder, path }) => ({
      id: folder.id,
      name: path,
    })),
    project: [
      ...organization.projects.map(({ id, name }) => ({ id, name })),
      ...folders.flatMap(({ folder, path }) =>
        folder.projects.map(({ id, name }) => ({
          id,
          name: `${path} / ${name}`,
        }))
      ),
    ],
  };
}

const fromHierarchy =
  (type: "organization" | "organizational_unit" | "project"): NodeLister =>
  async ({ organizationId }, signal) =>
    hierarchyOptions(
      (await hierarchyApi.get(organizationId, signal)).organization
    )[type];

const organizationListers: Partial<Record<IAMNodeType, NodeLister>> = {
  organization: fromHierarchy("organization"),
  organizational_unit: fromHierarchy("organizational_unit"),
  project: fromHierarchy("project"),
  virtual_machine: ({ organizationId }, signal) =>
    vmsApi.list(organizationId, signal),
  sandbox: ({ organizationId }, signal) =>
    sandboxesApi.list(organizationId, signal),
  site: ({ organizationId }, signal) => sitesApi.list(organizationId, signal),
  agent: ({ organizationId }, signal) => agentsApi.list(organizationId, signal),
};

const projectListers: Partial<Record<IAMNodeType, NodeLister>> = {
  image: ({ projectId }, signal) => imagesApi.list(projectId, signal),
  network: ({ projectId }, signal) => networksApi.list(projectId, signal),
  floating_ip: ({ projectId }, signal) => floatingIPsApi.list(projectId, signal),
  load_balancer: ({ projectId }, signal) =>
    loadBalancersApi.list(projectId, signal),
  security_group: ({ projectId }, signal) =>
    securityGroupsApi.list(projectId, signal),
  dns_zone: ({ projectId }, signal) => dnsApi.listZones(projectId, signal),
  volume: ({ projectId }, signal) => volumesApi.list(projectId, signal),
  volume_snapshot: ({ projectId }, signal) =>
    volumesApi.listProjectSnapshots(projectId, signal),
  service_account: ({ projectId }, signal) =>
    serviceAccountsApi.list(projectId, signal),
};

/**
 * A request for the resources of one type in the current organization or
 * project, or null when they can't be listed there.
 */
export function nodeOptionsRequest(
  type: IAMNodeType,
  scope: Partial<NodeScope>
): ((signal?: AbortSignal) => Promise<NodeOption[]>) | null {
  const lister =
    (scope.organizationId && organizationListers[type]) ||
    (scope.projectId && projectListers[type]);
  if (!lister) return null;
  return async (signal) =>
    (await lister(scope as NodeScope, signal)).flatMap((node) =>
      node.id ? [{ id: node.id, name: node.name ?? node.address ?? node.id }] : []
    );
}
