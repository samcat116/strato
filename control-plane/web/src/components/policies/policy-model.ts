import type {
  AccessPolicy,
  AccessPolicyCreateRequest,
  AccessPolicyEffect,
  AccessPolicyUpdateRequest,
  AccessPolicyWho,
  AccessPolicyWhoType,
  IAMNodeType,
} from "@/types/api";
import { changedFields } from "@/lib/changed-fields";
import { formatDate, formatDetailedDateTime, formatShortDate } from "@/lib/format-time";
import { formatLabel, type LabelTerm } from "@/lib/metadata";
import { NODE_TYPE_LABELS } from "@/components/governance/iam-nodes";

/** Someone or somewhere a policy names, with what people call it. */
export interface Named<Type extends string = string> {
  type: Type;
  id: string;
  name?: string;
  /** The project it is in, which tells two of one name apart. */
  project?: string;
  /** Only for a label in `who`: everyone who carries it. */
  label?: LabelTerm;
  /** Only for a place: what a resource there must have, all of it. */
  labels?: LabelTerm[];
  /** Only for a place: the keys that the resource must have in common with whoever asks. */
  sameLabels?: string[];
}

export type Principal = Named<AccessPolicyWhoType>;
export type Place = Named<IAMNodeType>;

/** Everyone who carries a label. It has no ID of its own that a form could know. */
export function labelPrincipal(label: LabelTerm): Principal {
  const name = formatLabel(label);
  return { type: "label", id: name, name, label };
}

export const isNarrowed = ({ labels, sameLabels }: Named) =>
  !!labels?.length || !!sameLabels?.length;

/** What a resource at a place must have, in the words of a list. */
export const narrowingTexts = ({ labels = [], sameLabels = [] }: Named): string[] => [
  ...labels.map(formatLabel),
  ...sameLabels.map((key) => `same ${key}`),
];

/** The same for two that a policy can't tell apart. */
export const itemKey = ({ type, id, labels = [], sameLabels = [] }: Named) =>
  JSON.stringify([type, id, labels.map(formatLabel).sort(), [...sameLabels].sort()]);

/** Where the policies apply that make people system admins. They belong to no organization. */
export const INSTALLATION: Place = {
  type: "platform",
  id: "00000000-0000-0000-0000-0000000000ff",
  name: "Whole installation",
};

/** A policy as the form and the file edit it. */
export interface PolicyDraft {
  name: string;
  description: string;
  effect: AccessPolicyEffect;
  permissions: string[];
  everyone: boolean;
  who: Principal[];
  except: Principal[];
  where: Place[];
  /** For a block that labels narrow: whether it also blocks what lacks one. */
  unlabeled: AccessPolicyEffect | null;
  /** An ISO timestamp, or null for no end. */
  until: string | null;
  /** A Cedar expression, or null for none. */
  when: string | null;
}

export function emptyDraft(where: Place[] = [], who: Principal[] = []): PolicyDraft {
  return {
    name: "",
    description: "",
    effect: "allow",
    permissions: [],
    everyone: false,
    who,
    except: [],
    where,
    unlabeled: null,
    until: null,
    when: null,
  };
}

/** A policy that makes people system admins, which is all it can do. */
export function systemAdminDraft(who?: Principal): PolicyDraft {
  return {
    ...emptyDraft([INSTALLATION], who && [who]),
    name: who?.name ? policyName(`${who.name}-system-admin`) : "",
    permissions: ["system-admin"],
  };
}

/** The nearest name that a policy can have. */
const policyName = (text: string) =>
  text.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(-63).replace(/^-/, "");

export function draftOf(policy: AccessPolicy): PolicyDraft {
  const people = (named: AccessPolicy["who"]): Principal[] =>
    named.map(({ key, value, ...item }) =>
      key === undefined ? item : labelPrincipal({ key, ...(value !== undefined && { value }) })
    );
  return {
    name: policy.name,
    description: policy.description ?? "",
    effect: policy.effect,
    permissions: policy.permissions,
    everyone: policy.everyone,
    who: people(policy.who),
    except: people(policy.except),
    where: policy.where,
    unlabeled: policy.unlabeled ?? null,
    until: policy.until ?? null,
    when: policy.when ?? null,
  };
}

/**
 * What a block does with what lacks a label. Blocking it is the safe choice, so it
 * is what the form starts with. Null where the question doesn't come up.
 */
export const unlabeledOf = (draft: PolicyDraft): AccessPolicyEffect | null =>
  draft.effect === "block" && draft.where.some(isNarrowed) ? (draft.unlabeled ?? "block") : null;

const people = (named: Principal[]): AccessPolicyWho[] =>
  named.map(({ type, id, label }) => (label ? { type, ...label } : { type, id }));

const places = (named: Place[]) =>
  named.map(({ type, id, labels, sameLabels }) => ({
    type,
    id,
    ...(labels?.length && { labels }),
    ...(sameLabels?.length && { sameLabels }),
  }));

export function createRequest(draft: PolicyDraft): AccessPolicyCreateRequest {
  const blocks = draft.effect === "block";
  const unlabeled = unlabeledOf(draft);
  return {
    name: draft.name,
    ...(draft.description && { description: draft.description }),
    effect: draft.effect,
    permissions: draft.permissions,
    everyone: blocks && draft.everyone,
    who: blocks && draft.everyone ? [] : people(draft.who),
    except: blocks ? people(draft.except) : [],
    where: places(draft.where),
    ...(unlabeled && { unlabeled }),
    ...(draft.until && { until: draft.until }),
    ...(draft.when?.trim() && { when: draft.when.trim() }),
  };
}

/** Only what changed, so that nobody else's edit is undone. Null when nothing did. */
export function updateRequest(
  policy: AccessPolicy,
  initial: PolicyDraft,
  draft: PolicyDraft
): AccessPolicyUpdateRequest | null {
  const fields = (value: PolicyDraft) => ({
    name: value.name,
    description: value.description || null,
    permissions: value.permissions,
    everyone: value.everyone,
    who: value.everyone ? [] : people(value.who),
    except: people(value.except),
    where: places(value.where),
    unlabeled: unlabeledOf(value),
    until: value.until,
    when: value.when?.trim() || null,
  });
  const changes = changedFields(fields(initial), fields(draft));
  return Object.keys(changes).length === 0
    ? null
    : { revision: policy.revision, ...changes };
}

/** What still keeps a draft from being saved, or null. The server checks the rest. */
export function missingPart(draft: PolicyDraft): string | null {
  if (draft.permissions.length === 0) return "Add at least one permission.";
  if (draft.who.length === 0 && !(draft.effect === "block" && draft.everyone)) {
    return "Add who it is for.";
  }
  if (draft.where.length === 0) return "Add where it applies.";
  return null;
}

// MARK: Words

const PRINCIPAL_LABELS: Record<AccessPolicyWhoType, string> = {
  user: "Person",
  group: "Group",
  service_account: "Service account",
  virtual_machine: "VM",
  sandbox: "Sandbox",
  workload: "Workload",
  label: "Label",
};

export function typeLabel(type: string): string {
  if (type === "virtual_machine") return "VM";
  return (
    PRINCIPAL_LABELS[type as AccessPolicyWhoType] ??
    NODE_TYPE_LABELS[type as IAMNodeType] ??
    type
  );
}

/** A type in the middle of a sentence. */
export function typeName(type: string): string {
  const label = typeLabel(type);
  return /^[A-Z]{2}/.test(label) ? label : label.toLowerCase();
}

/** The short type names that the command line and the files use. */
const SHORT_TYPES: Record<string, string> = {
  virtual_machine: "vm",
  organizational_unit: "folder",
};
const LONG_TYPES = Object.fromEntries(
  Object.entries(SHORT_TYPES).map(([long, short]) => [short, long])
);

export const shortType = (type: string) => SHORT_TYPES[type] ?? type;
export const longType = (type: string) => LONG_TYPES[type] ?? type;

/** What a file calls it: `billing/web-1`, or the ID of something without a name. */
export function pathOf({ id, name, project }: Named): string {
  if (!name) return id;
  return project ? `${project}/${name}` : name;
}

/** The services of the action catalog, as headings and in sentences. */
const SERVICES: Record<string, string> = {
  vm: "VMs",
  sandbox: "sandboxes",
  volume: "volumes",
  bucket: "buckets",
  objectstorage: "object storage",
  image: "images",
  network: "networks",
  floatingip: "floating IPs",
  loadbalancer: "load balancers",
  securitygroup: "security groups",
  dns: "DNS",
  site: "sites",
  agent: "agents",
  serviceaccount: "service accounts",
  org: "the organization",
  folder: "folders",
  project: "projects",
  group: "groups",
  user: "users",
  iam: "access",
  quota: "quotas",
  webhook: "webhooks",
  audit: "the audit log",
  label: "labels",
  operation: "operations",
  registrycredential: "registry credentials",
  scim: "SCIM",
  ssf: "shared signals",
};

export const serviceLabel = (service: string) => SERVICES[service] ?? service;

export const SHORTCUTS = ["viewer", "operator", "editor", "admin"] as const;

const capitalized = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);

/** `vm:runCommand` as "Run command: VMs", and `vm:editor` as "Editor on VMs". */
export function permissionLabel(permission: string): string {
  if (permission === "*") return "Everything";
  if (permission === "system-admin") return "System admin";
  const [service, verb] = permission.split(":");
  if (!verb) return capitalized(service);
  if (verb === "*") return `Everything on ${serviceLabel(service)}`;
  if ((SHORTCUTS as readonly string[]).includes(verb)) {
    return `${capitalized(verb)} on ${serviceLabel(service)}`;
  }
  const words = verb.replace(/([a-z])([A-Z])/g, "$1 $2").toLowerCase();
  return `${capitalized(words)}: ${serviceLabel(service)}`;
}

/** The last day a policy applies, for people to read. An end at midnight is the day before. */
export function lastDay(until: string): string {
  return formatShortDate(new Date(until).getTime() - 1);
}

/** When a policy ends, to the minute unless it applies for the whole last day. */
export function endText(until: string): string {
  const end = new Date(until);
  const next = new Date(end.getTime() + 1000);
  const wholeDay =
    end.getTime() % 86_400_000 === 0 || next.getHours() * 60 + next.getMinutes() === 0;
  return wholeDay ? `the end of ${lastDay(until)}` : formatDetailedDateTime(until);
}

/** How many days a policy goes without use before it is called unused. The server says the same. */
export const DAYS_UNTIL_UNUSED = 90;

const daysUntilUnusedAgo = () => new Date(Date.now() - DAYS_UNTIL_UNUSED * 86_400_000);

const isLongAgo = (time: string) => new Date(time) <= daysUntilUnusedAgo();

/** A day such as `2026-12-29`, which is one in UTC, for people to read. */
export const dayText = (day: string) =>
  formatDate(day, { year: "numeric", month: "short", day: "numeric", timeZone: "UTC" });

/** Whether nobody used a policy for long enough to wonder if it is needed. */
export function isUnused({ lastUsed, usageSince }: AccessPolicy): boolean {
  if (!usageSince || !isLongAgo(usageSince)) return false;
  // A day in UTC, all of which counts, since nothing says when on that day it was.
  return !lastUsed || lastUsed < daysUntilUnusedAgo().toISOString().slice(0, 10);
}

/** When a policy last allowed or blocked something. */
export function lastUsedText({ lastUsed, usageSince }: AccessPolicy): string {
  if (lastUsed) return dayText(lastUsed);
  if (!usageSince || !isLongAgo(usageSince)) return "Not yet";
  return `Not since ${formatShortDate(usageSince)}`;
}

/** Where a policy that people can't change here comes from, or null. */
export function sourceLabel(policy: AccessPolicy): string | null {
  switch (policy.origin) {
    case "files":
      return `From files in ${policy.originRef ?? "a repository"}`;
    case "sign_in":
      return "Made by sign-in";
    case "invitation":
      return "From an invitation";
    default:
      return null;
  }
}

/** The person's own words for a permission entry of a policy made from a custom role. */
export function permissionsOf(policy: AccessPolicy): string[] {
  if (policy.customRoleId) {
    return [`Custom role ${policy.customRoleName ?? policy.customRoleId}`];
  }
  return policy.permissions.map(permissionLabel);
}
