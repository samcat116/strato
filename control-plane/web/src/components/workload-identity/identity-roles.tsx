"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { NativeSelect } from "@/components/ui/native-select";
import {
  useBindableRoles,
  useRevokeProjectWorkload,
  useSetProjectWorkloadRole,
} from "@/lib/hooks";
import {
  useSetServiceAccountRole,
  type ServiceAccountRole,
} from "@/lib/hooks/use-project-integrations";
import { errorMessage } from "@/lib/errors";
import { warnAboutGrantCeilings } from "@/lib/grant-ceilings";
import type { Project } from "@/lib/api/projects";
import type {
  GrantWriteResponse,
  WorkloadIdentity,
  WorkloadIdentityRole,
} from "@/types/api";
import { policyText, roleLabel, seededRoles } from "./identity";
import { useGrantableProjects } from "./use-grantable-projects";

/**
 * The roles an identity holds, each changed on its own row. A service account
 * has one role, on its own project; anything else can have one on every project.
 */
export function IdentityRoles({
  identity,
  projects,
}: {
  identity: WorkloadIdentity;
  projects: Project[];
}) {
  const isAccount = identity.kind === "service_account";
  const [adding, setAdding] = useState(false);
  const editable = identity.roles.filter(isOnProject);
  // Its own projects are asked about even if the viewer can't read the project
  // itself, which leaves it off the list.
  const grantable = useGrantableProjects([
    ...projects.map((project) => project.id),
    ...editable.map((role) => role.nodeId),
    ...(identity.projectId ? [identity.projectId] : []),
  ]);
  const mayChange = (projectId: string | undefined) =>
    !!projectId && grantable.has(projectId);
  const taken = new Set(editable.map((role) => role.nodeId));
  const free = projects.filter(
    (project) => grantable.has(project.id) && !taken.has(project.id)
  );

  if (isAccount) {
    return (
      <ServiceAccountRoles
        identity={identity}
        canChange={mayChange(identity.projectId)}
      />
    );
  }
  return (
    <>
      {identity.roles.map((role) =>
        isOnProject(role) && mayChange(role.nodeId) ? (
          <WorkloadRoleRow
            key={`${role.nodeId}:${role.roleId}`}
            identity={identity}
            role={role}
          />
        ) : (
          <ReadOnlyRole key={`${role.nodeId}:${role.roleId}`} role={role} />
        )
      )}
      <Policies identity={identity} />
      {identity.roles.length === 0 && !adding && <NoRoles identity={identity} />}
      {adding ? (
        <AddRole
          identity={identity}
          projects={free}
          onDone={() => setAdding(false)}
        />
      ) : (
        free.length > 0 && (
          <Button
            variant="ghost"
            size="sm"
            className="-ml-3"
            onClick={() => setAdding(true)}
          >
            <Plus />
            Add Role
          </Button>
        )
      )}
    </>
  );
}

type ProjectRole = WorkloadIdentityRole & { nodeId: string };

const isOnProject = (role: WorkloadIdentityRole): role is ProjectRole =>
  role.nodeType === "project" && !!role.nodeId;

/** What it may do without a role. Changed where policies are. */
function Policies({ identity }: { identity: WorkloadIdentity }) {
  return identity.policies.map((policy, index) => (
    <div
      key={policy.id ?? index}
      className="flex min-h-10 items-center border-b border-border break-words"
    >
      {policyText(policy)}
    </div>
  ));
}

function NoRoles({ identity }: { identity: WorkloadIdentity }) {
  if (identity.policies.length > 0) return null;
  return (
    <p className="text-muted-foreground">
      No role here. Give it one to let it call the Strato API.
    </p>
  );
}

function ReadOnlyRole({ role }: { role: WorkloadIdentityRole }) {
  return (
    <div className="flex min-h-10 items-center gap-3 border-b border-border">
      <span className="min-w-0 flex-1 truncate">
        {role.nodeName ?? "Something you can't see"}
      </span>
      <span>{roleLabel(role.roleName)}</span>
    </div>
  );
}

function RoleSelectRow({
  label,
  value,
  options,
  disabled,
  onChange,
}: {
  label: string;
  value: string;
  options: { value: string; label: string }[];
  disabled: boolean;
  onChange: (value: string) => void;
}) {
  return (
    <div className="flex items-center gap-3 border-b border-border pb-2">
      <span className="min-w-0 flex-1 truncate" title={label}>
        {label}
      </span>
      <NativeSelect
        aria-label={`Role on ${label}`}
        className="w-36 shrink-0"
        value={value}
        disabled={disabled}
        onChange={(event) => onChange(event.target.value)}
      >
        <option value="">No role</option>
        {options.map((option) => (
          <option key={option.value} value={option.value}>
            {option.label}
          </option>
        ))}
      </NativeSelect>
    </div>
  );
}

function WorkloadRoleRow({
  identity,
  role,
}: {
  identity: WorkloadIdentity;
  role: ProjectRole;
}) {
  const roles = useBindableRoles("project", role.nodeId);
  const set = useSetProjectWorkloadRole(role.nodeId);
  const revoke = useRevokeProjectWorkload(role.nodeId);
  const project = role.nodeName ?? "this project";
  const options = (roles.data ?? []).map(({ id, name }) => ({
    value: id,
    label: roleLabel(name),
  }));
  if (!options.some((option) => option.value === role.roleId)) {
    options.unshift({ value: role.roleId, label: roleLabel(role.roleName) });
  }

  const handleChange = (roleId: string) =>
    save(
      roleId
        ? () => set.mutateAsync({ registrationId: identity.id, role: roleId })
        : () => revoke.mutateAsync(identity.id),
      identity.name,
      options.find((option) => option.value === roleId)?.label,
      project
    );

  return (
    <RoleSelectRow
      label={project}
      value={role.roleId}
      options={options}
      disabled={roles.isLoading || set.isPending || revoke.isPending}
      onChange={(roleId) => void handleChange(roleId)}
    />
  );
}

function ServiceAccountRoles({
  identity,
  canChange,
}: {
  identity: WorkloadIdentity;
  canChange: boolean;
}) {
  const set = useSetServiceAccountRole(identity.id);
  const own = identity.roles.filter((role) => role.nodeId === identity.projectId);
  const elsewhere = identity.roles.filter((role) => role.nodeId !== identity.projectId);
  const current = own[0]?.roleName ?? "";
  const options: { value: string; label: string }[] = seededRoles.map((role) => ({
    value: role,
    label: roleLabel(role),
  }));
  // One that the organization made, which only the API can give an account.
  if (current && !options.some((option) => option.value === current)) {
    options.unshift({ value: current, label: current });
  }
  const project = identity.projectName ?? "its project";

  return (
    <>
      {canChange && own.length < 2 ? (
        <RoleSelectRow
          label={project}
          value={current}
          options={options}
          disabled={set.isPending}
          onChange={(role) =>
            void save(
              () => set.mutateAsync((role || null) as ServiceAccountRole | null),
              identity.name,
              role && roleLabel(role),
              project
            )
          }
        />
      ) : (
        own.map((role) => <ReadOnlyRole key={role.roleId} role={role} />)
      )}
      {elsewhere.map((role) => (
        <ReadOnlyRole key={`${role.nodeId}:${role.roleId}`} role={role} />
      ))}
      <Policies identity={identity} />
      {identity.roles.length === 0 && <NoRoles identity={identity} />}
    </>
  );
}

function AddRole({
  identity,
  projects,
  onDone,
}: {
  identity: WorkloadIdentity;
  projects: Project[];
  onDone: () => void;
}) {
  const [projectId, setProjectId] = useState(
    () =>
      projects.find((project) => project.id === identity.projectId)?.id ??
      projects[0].id
  );
  // The viewer can lose the right to give out roles there while this is open.
  const isOffered = projects.some((project) => project.id === projectId);
  const [roleId, setRoleId] = useState("");
  const roles = useBindableRoles("project", projectId);
  const set = useSetProjectWorkloadRole(projectId);

  const handleAdd = async () => {
    const saved = await save(
      () => set.mutateAsync({ registrationId: identity.id, role: roleId }),
      identity.name,
      roleLabel(roles.data?.find((role) => role.id === roleId)?.name ?? "new"),
      projects.find((project) => project.id === projectId)?.name ?? "the project"
    );
    if (saved) onDone();
  };

  return (
    <form
      className="space-y-2"
      onSubmit={(event) => {
        event.preventDefault();
        void handleAdd();
      }}
    >
      <div className="flex gap-2">
        <NativeSelect
          aria-label="Project for the new role"
          value={isOffered ? projectId : ""}
          disabled={set.isPending}
          onChange={(event) => {
            setProjectId(event.target.value);
            setRoleId("");
          }}
        >
          {!isOffered && (
            <option value="" disabled>
              Choose a project
            </option>
          )}
          {projects.map((project) => (
            <option key={project.id} value={project.id}>
              {project.name}
            </option>
          ))}
        </NativeSelect>
        <NativeSelect
          aria-label="New role"
          value={roleId}
          disabled={set.isPending || !roles.data}
          onChange={(event) => setRoleId(event.target.value)}
        >
          <option value="">{roles.isError ? "No roles to give" : "Role…"}</option>
          {roles.data?.map((role) => (
            <option key={role.id} value={role.id}>
              {roleLabel(role.name)}
            </option>
          ))}
        </NativeSelect>
      </div>
      <div className="flex gap-2">
        <Button type="submit" size="sm" disabled={!isOffered || !roleId || set.isPending}>
          Add Role
        </Button>
        <Button
          type="button"
          size="sm"
          variant="ghost"
          disabled={set.isPending}
          onClick={onDone}
        >
          Cancel
        </Button>
      </div>
    </form>
  );
}

/** Saves a role, or its removal when `role` is empty, and says how it went. */
async function save(
  change: () => Promise<unknown>,
  name: string,
  role: string | undefined,
  project: string
): Promise<boolean> {
  try {
    const result = await change();
    toast.success(
      role ? `${name} now has ${role} on ${project}` : `${name} no longer has a role on ${project}`
    );
    if (role) {
      warnAboutGrantCeilings(result as GrantWriteResponse | undefined, `${name}'s ${role} role`);
    }
    return true;
  } catch (error) {
    toast.error(errorMessage(error, "Failed to change the role"));
    return false;
  }
}
