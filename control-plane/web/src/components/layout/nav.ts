import type { LucideIcon } from "lucide-react";
import {
  Archive,
  Boxes,
  Building2,
  Camera,
  CircleArrowUp,
  CircleUser,
  Container,
  Cpu,
  Database,
  Fingerprint,
  FolderKanban,
  Gauge,
  Globe,
  Globe2,
  HardDrive,
  Key,
  KeyRound,
  TerminalSquare,
  Layers,
  LayoutGrid,
  MapPin,
  Network,
  Rows3,
  Scale,
  ScrollText,
  SearchCheck,
  Server,
  ServerCog,
  Settings,
  Shield,
  ShieldAlert,
  UserCog,
  Users,
  UsersRound,
  Webhook,
} from "lucide-react";

export interface NavItem {
  label: string;
  /** Omit for pure grouping toplines (e.g. Storage) that only expand children. */
  href?: string;
  /** Other route prefixes that belong to this item, besides `href`. */
  alsoAt?: string[];
  icon: LucideIcon;
  /** Only for system administrators. Set it on a topline. */
  adminOnly?: boolean;
  children?: NavItem[];
}

/**
 * Two-level sidebar tree. Toplines with an `href` are links; toplines with only
 * `children` are collapsible groups. What belongs to the whole installation, and
 * so only to system administrators, is in System.
 */
export const navTree: NavItem[] = [
  { label: "Overview", href: "/dashboard", icon: LayoutGrid },
  {
    label: "Compute",
    icon: Server,
    children: [
      { label: "Virtual Machines", href: "/vms", icon: Rows3 },
      { label: "Sandboxes", href: "/sandboxes", icon: Container },
      { label: "Images", href: "/images", icon: Layers },
    ],
  },
  {
    label: "Infrastructure",
    icon: Boxes,
    children: [
      { label: "Agents", href: "/agents", icon: Cpu },
      { label: "Sites", href: "/sites", icon: MapPin },
    ],
  },
  {
    label: "Networking",
    icon: Globe,
    children: [
      { label: "Networks", href: "/networks", icon: Globe },
      { label: "Load Balancers", href: "/load-balancers", icon: Scale },
      { label: "Floating IPs", href: "/floating-ips", icon: Globe2 },
      { label: "DNS Zones", href: "/dns-zones", icon: Network },
      { label: "Security Groups", href: "/security-groups", icon: Shield },
    ],
  },
  {
    label: "Storage",
    icon: HardDrive,
    children: [
      { label: "Devices", href: "/storage/devices", icon: HardDrive },
      { label: "Volumes", href: "/storage/volumes", icon: Database },
      { label: "Snapshots", href: "/storage/snapshots", icon: Camera },
      { label: "Buckets", href: "/storage/buckets", icon: Archive },
    ],
  },
  {
    label: "Organization",
    icon: Building2,
    children: [
      { label: "Members", href: "/access/members", icon: UserCog },
      { label: "Audit Log", href: "/access/audit", icon: ScrollText },
    ],
  },
  {
    label: "Access",
    icon: Shield,
    children: [
      { label: "Projects", href: "/projects", alsoAt: ["/folders"], icon: FolderKanban },
      { label: "Quotas", href: "/quotas", icon: Gauge },
      { label: "Groups", href: "/access/groups", icon: UsersRound },
      {
        label: "Policies",
        href: "/access/policies",
        alsoAt: ["/access/roles", "/access/custom-policies"],
        icon: Scale,
      },
      { label: "Check Access", href: "/access/check", icon: SearchCheck },
      { label: "API Keys", href: "/settings/api-keys", icon: Key },
      { label: "CLI Sessions", href: "/settings/cli-sessions", icon: TerminalSquare },
      {
        label: "Project Integrations",
        href: "/settings/project-integrations",
        icon: KeyRound,
      },
      {
        label: "Workload Identity",
        href: "/workload-identity",
        icon: Fingerprint,
      },
    ],
  },
  {
    label: "Settings",
    icon: Settings,
    children: [
      // Deployed proxies (deploy/compose/nginx.conf, helm ingress) send the
      // whole /organizations/ prefix to the control plane for SCIM, so
      // frontend pages must not live under it.
      { label: "Profile", href: "/settings/profile", icon: CircleUser },
      { label: "Organization", href: "/settings/organization", icon: Building2 },
      { label: "Webhooks", href: "/settings/webhooks", icon: Webhook },
    ],
  },
  {
    label: "System",
    icon: ServerCog,
    adminOnly: true,
    children: [
      { label: "Users", href: "/admin/users", icon: Users },
      { label: "Organizations", href: "/admin/organizations", icon: Building2 },
      {
        label: "Workload Registrations",
        href: "/admin/workload-registrations",
        icon: Fingerprint,
      },
      { label: "Updates", href: "/admin/updates", icon: CircleArrowUp },
      { label: "Governance", href: "/admin/governance", icon: ShieldAlert },
      { label: "Audit Log", href: "/admin/audit", icon: ScrollText },
    ],
  },
];

/** The toplines that a person sees. */
export function visibleNav(isSystemAdmin: boolean): NavItem[] {
  return navTree.filter((item) => !item.adminOnly || isSystemAdmin);
}

/** Matches the item's route and any nested route (e.g. /vms/detail highlights Virtual Machines). */
export function isNavActive(pathname: string, { href, alsoAt = [] }: NavItem): boolean {
  return [href, ...alsoAt].some(
    (prefix) => prefix && (pathname === prefix || pathname.startsWith(`${prefix}/`))
  );
}

/** True if this node's own route or any descendant route matches the current path. */
export function isSectionActive(pathname: string, item: NavItem): boolean {
  if (isNavActive(pathname, item)) return true;
  return item.children?.some((child) => isSectionActive(pathname, child)) ?? false;
}

/** All linkable items flattened depth-first (toplines and their children). */
export function flattenNav(nodes: NavItem[] = navTree): NavItem[] {
  return nodes.flatMap((node) => [
    ...(node.href ? [node] : []),
    ...(node.children ? flattenNav(node.children) : []),
  ]);
}

export function pageTitle(pathname: string): string {
  // Prefer the longest matching href so /storage/volumes wins over a shorter prefix.
  const match = flattenNav()
    .filter((item) => isNavActive(pathname, item))
    .sort((a, b) => (b.href!.length ?? 0) - (a.href!.length ?? 0))[0];
  return match?.label ?? "Strato";
}
