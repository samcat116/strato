import { useMemo } from "react";
import { useQuery } from "@tanstack/react-query";

import { hierarchyOptions } from "@/components/governance/iam-nodes";
import { workloadIdentityApi } from "@/lib/api/workload-identity";
import {
  useActionCatalog,
  useGroups,
  useHierarchy,
  useOrganizationMembers,
  useSandboxes,
  useUsers,
  useVMs,
} from "@/lib/hooks";
import type { AccessPolicyEffect } from "@/types/api";
import type { PickerOption } from "./option-picker";
import {
  labelPrincipal,
  permissionLabel,
  serviceLabel,
  SHORTCUTS,
  type Place,
  type Principal,
} from "./policy-model";

export interface NamedOption<Item> extends PickerOption {
  item: Item;
}

const keyOf = ({ type, id }: { type: string; id: string }) => `${type}/${id}`;

/**
 * Who and where the viewer can pick from. A list they may not read is left out,
 * and what isn't listed can still be named in words.
 */
export function useNameOptions(organizationId: string): {
  principals: NamedOption<Principal>[];
  places: NamedOption<Place>[];
  /** Whether more names can still turn up. */
  isLoading: boolean;
} {
  const { data: members = [], isLoading: membersLoading } = useOrganizationMembers(organizationId);
  const { data: groups = [], isLoading: groupsLoading } = useGroups(organizationId);
  const { data: vms = [], isLoading: vmsLoading } = useVMs();
  const { data: sandboxes = [], isLoading: sandboxesLoading } = useSandboxes();
  const { data: hierarchy, isLoading: treeLoading } = useHierarchy(organizationId);
  const { data: identities, isLoading: identitiesLoading } = useQuery({
    queryKey: ["workload-identities", organizationId, "policy-options"],
    queryFn: ({ signal }) =>
      workloadIdentityApi.list(
        organizationId,
        { includeIdle: true },
        { limit: 500, offset: 0 },
        signal
      ),
    enabled: !!organizationId,
    retry: false,
  });

  const isLoading =
    membersLoading || groupsLoading || identitiesLoading || vmsLoading || sandboxesLoading || treeLoading;

  return useMemo(() => {
    const tree = hierarchy && hierarchyOptions(hierarchy.organization);
    // With the folders in front, to tell two of one name apart.
    const projects = new Map(tree?.project.map(({ id, name }) => [id, name]));
    const nameOf = (path?: string) => path?.split(" / ").at(-1);
    const machine = (
      type: "virtual_machine" | "sandbox",
      { id, name, projectId }: { id: string; name: string; projectId?: string | null }
    ) => ({
      item: { type, id, name, project: nameOf(projects.get(projectId ?? "")) },
      label: name,
      detail: projects.get(projectId ?? ""),
    });
    const machines = [
      ...vms.map((vm) => ({ ...machine("virtual_machine", vm), group: "VMs" })),
      ...sandboxes.map((sandbox) => ({
        ...machine("sandbox", sandbox),
        group: "Sandboxes",
      })),
    ];

    // What people and machines carry comes from their groups.
    const labels = new Map<string, Set<string>>();
    for (const [key, value] of groups.flatMap((group) => Object.entries(group.labels ?? {}))) {
      labels.set(key, (labels.get(key) ?? new Set()).add(value));
    }

    const principals: Omit<NamedOption<Principal>, "key">[] = [
      ...groups.map(({ id, name }) => ({
        item: { type: "group" as const, id, name },
        label: name,
        group: "Groups",
      })),
      ...[...labels].sort().flatMap(([key, values]) => [
        ...[...values].sort().map((value) => ({ item: labelPrincipal({ key, value }) })),
        { item: labelPrincipal({ key }), detail: "Any value" },
      ]).map((option) => ({ ...option, label: option.item.name!, group: "Labels of groups" })),
      ...members.map(({ id, username, displayName, email }) => ({
        item: { type: "user" as const, id, name: username },
        label: displayName || username,
        detail: email,
        group: "People",
      })),
      ...machines,
      ...(identities?.items ?? []).flatMap((identity) => {
        if (identity.kind === "service_account") {
          return {
            item: {
              type: "service_account" as const,
              id: identity.id,
              name: identity.name,
              project: identity.projectName,
            },
            label: identity.name,
            detail: identity.projectName,
            group: "Service accounts",
          };
        }
        if (identity.kind === "workload") {
          return {
            item: { type: "workload" as const, id: identity.id, name: identity.name },
            label: identity.name,
            group: "Other workloads",
          };
        }
        return [];
      }),
    ];
    const places: Omit<NamedOption<Place>, "key">[] = [
      ...(tree
        ? ([
            ["organization", "Organization"],
            ["organizational_unit", "Folders"],
            ["project", "Projects"],
          ] as const).flatMap(([type, group]) =>
            tree[type].map(({ id, name }) => ({
              item: { type, id, name: nameOf(name) },
              label: name,
              group,
            }))
          )
        : []),
      ...machines,
    ];
    return {
      principals: principals.map((option) => ({ ...option, key: keyOf(option.item) })),
      places: places.map((option) => ({ ...option, key: keyOf(option.item) })),
      isLoading,
    };
  }, [groups, hierarchy, identities, isLoading, members, sandboxes, vms]);
}

/**
 * Who can become system admin: everyone with an account, and the service accounts
 * among the names of an organization.
 */
export function useSystemAdminOptions(
  enabled: boolean,
  { principals }: { principals: NamedOption<Principal>[] }
): NamedOption<Principal>[] {
  const { data: users } = useUsers(enabled);
  return useMemo(
    () => [
      ...(users ?? []).map(({ id, username, displayName, email }) => ({
        key: `user/${id}`,
        item: { type: "user" as const, id, name: username },
        label: displayName || username,
        detail: email,
        group: "People",
      })),
      ...principals.filter(({ item }) => item.type === "service_account"),
    ],
    [principals, users]
  );
}

/** Types people share most often come first. */
const FIRST_SERVICES = ["vm", "sandbox", "volume", "image", "network"];

/** Shortcuts for one type, then single permissions, then the wide ones. */
export function usePermissionOptions(effect: AccessPolicyEffect): PickerOption[] {
  const { data: catalog } = useActionCatalog();
  return useMemo(() => {
    const services = [...(catalog ?? [])]
      .filter(({ service }) => service !== "platform")
      .sort((a, b) => {
        const rank = ({ service }: { service: string }) => {
          const index = FIRST_SERVICES.indexOf(service);
          return index < 0 ? FIRST_SERVICES.length : index;
        };
        return rank(a) - rank(b) || a.service.localeCompare(b.service);
      });
    const actions = services.flatMap((service) => service.actions);
    const covers = (list: typeof actions, shortcut: string) =>
      list.filter(({ roles }) => roles.includes(shortcut)).length;
    const counted = (count: number) =>
      `${count} permission${count === 1 ? "" : "s"}`;

    const typed = services.flatMap(({ service, actions }) => {
      let covered = 0;
      const options: PickerOption[] = SHORTCUTS.flatMap((shortcut) => {
        const count = covers(actions, shortcut);
        // Admin isn't limited to a type, and a set that adds nothing isn't one.
        if (shortcut === "admin" || count === covered) return [];
        covered = count;
        const key = `${service}:${shortcut}`;
        return {
          key,
          label: permissionLabel(key),
          detail: counted(count),
          group: "Sets for one type",
        };
      });
      if (effect === "block") {
        options.push({
          key: `${service}:*`,
          label: permissionLabel(`${service}:*`),
          detail: counted(actions.length),
          group: "Sets for one type",
        });
      }
      return options;
    });
    return [
      ...typed,
      ...actions.map(({ action, service }) => ({
        key: action,
        label: permissionLabel(action),
        detail: action,
        group: `Single permissions for ${serviceLabel(service)}`,
      })),
      ...SHORTCUTS.map((shortcut) => ({
        key: shortcut,
        label: permissionLabel(shortcut),
        detail: counted(covers(actions, shortcut)),
        group: "Sets for every type of resource",
      })),
      ...(effect === "block"
        ? [
            {
              key: "*",
              label: permissionLabel("*"),
              detail: counted(actions.length),
              group: "Sets for every type of resource",
            },
          ]
        : []),
    ];
  }, [catalog, effect]);
}
