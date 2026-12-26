"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { ApiError } from "@/lib/api/client";
import { serviceAccountsApi, type ServiceAccount } from "@/lib/api/platform-services";
import type { ServiceAccountRole } from "@/lib/hooks/use-project-integrations";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
import type { Project } from "@/lib/api/projects";
import { roleLabel, seededRoles } from "./identity";

/**
 * Lets something outside Strato act in it: a service account with a SPIFFE ID
 * and a role, which are three requests. When one fails, the dialog stays open and
 * the next try goes on from there instead of making a second account.
 */
export function ConnectWorkloadDialog({
  projects,
  onConnected,
  onOpenChange,
}: {
  projects: Project[];
  onConnected: (id: string) => void;
  onOpenChange: (open: boolean) => void;
}) {
  const [name, setName] = useState("");
  const [projectId, setProjectId] = useState(projects[0]?.id ?? "");
  const [role, setRole] = useState<ServiceAccountRole>("viewer");
  const [spiffeId, setSpiffeId] = useState("");
  const [account, setAccount] = useState<ServiceAccount>();
  const [isNamed, setIsNamed] = useState(false);
  /** What the last try asked for without learning whether it happened. */
  const [unanswered, setUnanswered] = useState<{ projectId: string; name: string }>();

  const createAccount = async () => {
    const wanted = { projectId, name: name.trim() };
    if (unanswered?.projectId === wanted.projectId && unanswered.name === wanted.name) {
      const made = await findBareAccount(wanted.projectId, wanted.name);
      if (made) return made;
    }
    try {
      return await serviceAccountsApi.create(wanted.projectId, { name: wanted.name });
    } catch (error) {
      setUnanswered(isUnanswered(error) ? wanted : undefined);
      throw error;
    }
  };

  const connect = useInvalidatingMutation(
    async () => {
      const created = account ?? (await createAccount());
      setAccount(created);
      // The role comes last, so that nothing has access before all of it worked.
      if (!isNamed) {
        // An earlier try may have got this far without hearing back.
        const names = account ? await serviceAccountsApi.listRegistrations(created.id) : [];
        if (!names.some((registration) => registration.spiffeId === spiffeId.trim())) {
          await serviceAccountsApi.createRegistration(created.id, spiffeId.trim());
        }
        setIsNamed(true);
      }
      await serviceAccountsApi.setProjectRole(created.id, role);
      return created;
    },
    () => [["workload-identities"], ["service-accounts"]]
  );

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Connect a Workload"
      description="For software that runs outside Strato, such as a CI job. It signs in with its SPIFFE ID and may do what its role allows. VMs and sandboxes already have an identity."
      submitLabel={account ? "Try Again" : "Connect Workload"}
      pendingLabel="Connecting…"
      successMessage={`${name.trim()} connected`}
      errorFallback="Failed to connect the workload"
      onSubmit={async () => onConnected((await connect.mutateAsync(undefined)).id)}
    >
      <Field id="workload-name" label="Name">
        <Input
          id="workload-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          placeholder="ci-deployer"
          disabled={!!account}
          required
          autoFocus
        />
      </Field>
      <Field id="workload-spiffe-id" label="SPIFFE ID">
        <Input
          id="workload-spiffe-id"
          value={spiffeId}
          onChange={(event) => setSpiffeId(event.target.value)}
          placeholder="spiffe://example.org/ci/deploy"
          className="font-mono"
          disabled={isNamed}
          required
        />
      </Field>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="workload-project" label="Project">
          <NativeSelect
            id="workload-project"
            value={projectId}
            onChange={(event) => setProjectId(event.target.value)}
            disabled={!!account}
            required
          >
            {projects.map((project) => (
              <option key={project.id} value={project.id}>
                {project.name}
              </option>
            ))}
          </NativeSelect>
        </Field>
        <Field id="workload-role" label="Role">
          <NativeSelect
            id="workload-role"
            value={role}
            onChange={(event) => setRole(event.target.value as ServiceAccountRole)}
          >
            {seededRoles.map((value) => (
              <option key={value} value={value}>
                {roleLabel(value)}
              </option>
            ))}
          </NativeSelect>
        </Field>
      </div>
      {account && (
        <p className="text-sm text-warning">
          The service account {account.name} exists, but{" "}
          {isNamed ? "it has no role yet." : "nothing can use it yet."}
        </p>
      )}
    </FormDialog>
  );
}

/** Whether a request may have worked although it failed: no answer, or a gateway's. */
function isUnanswered(error: unknown): boolean {
  return !(error instanceof ApiError) || error.status >= 500;
}

/**
 * The account that an unanswered request made. One that has a role or a SPIFFE
 * ID is somebody else's, and gets the "already exists" answer instead.
 */
async function findBareAccount(
  projectId: string,
  name: string
): Promise<ServiceAccount | undefined> {
  const account = (await serviceAccountsApi.list(projectId)).find(
    (candidate) => candidate.name === name && candidate.projectRoles.length === 0
  );
  if (!account) return undefined;
  const names = await serviceAccountsApi.listRegistrations(account.id);
  return names.length === 0 ? account : undefined;
}
