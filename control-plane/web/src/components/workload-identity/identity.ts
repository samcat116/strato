import { Container, Globe, KeyRound, Server, type LucideIcon } from "lucide-react";
import { identityDaemonStatus } from "@/components/vms/vm-identity-card";
import type {
  AccessPolicyNameType,
  WorkloadIdentity,
  WorkloadIdentityHost,
  WorkloadIdentityKind,
  WorkloadIdentityRole,
} from "@/types/api";

export const kindIcons: Record<WorkloadIdentityKind, LucideIcon> = {
  service_account: KeyRound,
  vm: Server,
  sandbox: Container,
  workload: Globe,
};

const kindLabels: Record<WorkloadIdentityKind, string> = {
  service_account: "Service account",
  vm: "VM",
  sandbox: "Sandbox",
  workload: "Workload",
};

/** How a policy names it: a VM or sandbox by its own ID. */
export function principalOf({ kind, id, resourceId }: WorkloadIdentity): {
  type: AccessPolicyNameType;
  id: string;
} {
  if (kind === "vm") return { type: "virtual_machine", id: resourceId ?? id };
  if (kind === "sandbox") return { type: "sandbox", id: resourceId ?? id };
  return { type: kind, id };
}

/** "VM in web", or that Strato doesn't run it. */
export function identityPlace(identity: WorkloadIdentity): string {
  if (identity.kind === "workload") return "Runs outside Strato";
  const kind = kindLabels[identity.kind];
  return identity.projectName ? `${kind} in ${identity.projectName}` : kind;
}

export const seededRoles = ["viewer", "operator", "editor", "admin"] as const;

/** The built-in roles are stored in lower case; an organization's own as typed. */
export function roleLabel(name: string): string {
  return (seededRoles as readonly string[]).includes(name)
    ? name[0].toUpperCase() + name.slice(1)
    : name;
}

/** "Custom policy deploy-vms", for access that Cedar text gives. */
export function policyText({ name }: WorkloadIdentity["policies"][number]): string {
  return name ? `Custom policy ${name}` : "A custom policy you can't read";
}

/** What the server calls a policy that no single role describes. */
const SET_BY_POLICY = "(set by a policy)";

export function roleText(role: WorkloadIdentityRole): string {
  if (role.roleName === SET_BY_POLICY) {
    return `Some permissions on ${role.nodeName ?? "something you can't see"}`;
  }
  return `${roleLabel(role.roleName)} on ${role.nodeName ?? "something you can't see"}`;
}

/** What stops an identity from working, or undefined when nothing known does. */
export function identityProblem(
  identity: WorkloadIdentity,
  now: number
): string | undefined {
  if (identity.kind === "service_account" && identity.spiffeIds.length === 0) {
    return "No SPIFFE ID, so nothing can use it";
  }
  if (!identity.certificateSpiffeId) return undefined;
  if (identity.certificateNameOutdated) {
    return "Certificate is for another organization";
  }
  if (identity.kind !== "vm") return undefined;
  switch (identityDaemonStatus(identity, now)) {
    case "Not installed":
      return "No identity daemon, so it gets no certificate";
    case "Not connected":
      return "Identity daemon not connected";
    case "Incompatible":
      return "Identity daemon too old or too new for its host";
    default:
      return undefined;
  }
}

const guests = (count: number) => `${count} ${count === 1 ? "guest" : "guests"}`;

/** The worst thing a host said about its guests' certificates. */
export function hostNote(host: WorkloadIdentityHost): {
  text: string;
  warning: boolean;
} {
  if (host.status !== "online") {
    return { text: "Offline, so its guests are unknown", warning: host.certificates > 0 };
  }
  const { health } = host;
  if (health && health.needingAttention > 0) {
    const text =
      health.refused > 0
        ? `${guests(health.refused)} can't get a certificate`
        : health.expiring > 0
          ? `${guests(health.expiring)} with a certificate about to expire`
          : health.failing > 0
            ? `${guests(health.failing)} can't renew`
            : health.incompatible > 0
              ? `${guests(health.incompatible)} with an incompatible identity daemon`
              : `${guests(health.disconnected)} without an identity daemon connection`;
    return { text, warning: true };
  }
  if (health && health.waiting > 0) {
    // Right after a guest starts this is normal, so it is no warning.
    return { text: `${guests(health.waiting)} waiting for a certificate`, warning: false };
  }
  if (host.certificates === 0) return { text: "No certificates in use", warning: false };
  return health
    ? { text: "Every certificate is current", warning: false }
    : { text: "Nothing reported yet", warning: false };
}
