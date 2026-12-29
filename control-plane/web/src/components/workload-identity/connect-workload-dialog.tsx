"use client";

import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { ApiError } from "@/lib/api/client";
import { accessPoliciesApi } from "@/lib/api/access-policies";
import { serviceAccountsApi, type ServiceAccount } from "@/lib/api/platform-services";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
import type { Project } from "@/lib/api/projects";
import type { AccessPolicyCreateRequest } from "@/types/api";
import { roleLabel, seededRoles } from "./identity";

/**
 * Lets something outside Strato act in it: a service account, a SPIFFE ID for it
 * and a policy that names it, which are three requests. When one fails, the dialog stays open and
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
  // The viewer can lose the right to give access there while this is open.
  const isOffered = projects.some((project) => project.id === projectId);
  const [access, setAccess] = useState<(typeof seededRoles)[number]>("viewer");
  const [spiffeId, setSpiffeId] = useState("");
  const [account, setAccount] = useState<ServiceAccount>();
  const [isNamed, setIsNamed] = useState(false);
  /** Set once the SPIFFE ID may be on the account, so that no second one is added. */
  const [mayBeNamed, setMayBeNamed] = useState(false);
  /** Set once the policy may exist, so that no second one is made. */
  const [mayHaveAccess, setMayHaveAccess] = useState(false);
  /** The account an earlier try asked for without hearing whether it was made. */
  const [unanswered, setUnanswered] = useState<{ projectId: string; name: string }>();

  const queryClient = useQueryClient();

  const createAccount = async () => {
    const wanted = { projectId, name: name.trim() };
    try {
      return await serviceAccountsApi.create(wanted.projectId, { name: wanted.name });
    } catch (error) {
      if (isUnanswered(error)) {
        setUnanswered(wanted);
      } else if (
        error instanceof ApiError &&
        error.status === 409 &&
        unanswered?.projectId === wanted.projectId &&
        unanswered.name === wanted.name
      ) {
        // It may also be somebody else's, with access of its own, so a person
        // has to look before a SPIFFE ID is added to it.
        void queryClient.invalidateQueries({ queryKey: ["workload-identities"] });
        throw new Error(
          `${wanted.name} exists, maybe from your last try. If it is yours, open it in the list and add the SPIFFE ID and a policy there.`
        );
      }
      throw error;
    }
  };

  const nameAccount = async (id: string) => {
    const wanted = spiffeId.trim();
    try {
      await serviceAccountsApi.createRegistration(id, wanted);
    } catch (error) {
      if (isUnanswered(error)) setMayBeNamed(true);
      const status = error instanceof ApiError ? error.status : undefined;
      if (account && status === 409) {
        // An earlier try may have got this far without hearing back.
        const names = await serviceAccountsApi.listRegistrations(id);
        if (names.some(({ spiffeId }) => spiffeId === storedSpiffeId(wanted))) return;
      }
      // Invalid or somebody else's, so no earlier try added it either.
      if (status === 400 || status === 409) setMayBeNamed(false);
      throw error;
    }
  };

  const giveAccess = async ({ id, name }: ServiceAccount) => {
    if (mayHaveAccess) {
      // An earlier try may have got this far without hearing back.
      const policies = await accessPoliciesApi.list({ who: `service_account/${id}` });
      if (policies.some(({ who }) => who.length === 1 && who[0].id === id)) return;
      setMayHaveAccess(false);
    }
    const project = projects.find((project) => project.id === projectId)?.name ?? "";
    try {
      await createPolicy(`${name}-${access}-${project}`, {
        effect: "allow",
        permissions: [access],
        who: [{ type: "service_account", id }],
        where: [{ type: "project", id: projectId }],
      });
    } catch (error) {
      if (isUnanswered(error)) setMayHaveAccess(true);
      throw error;
    }
  };

  const connect = useInvalidatingMutation(
    async () => {
      const created = account ?? (await createAccount());
      setAccount(created);
      // The policy comes last, so that nothing has access before all of it worked.
      if (!isNamed) {
        await nameAccount(created.id);
        setIsNamed(true);
      }
      await giveAccess(created);
      return created;
    },
    () => [["workload-identities"], ["service-accounts"], ["access-policies"]]
  );

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Connect a Workload"
      info="For software that runs outside Strato, such as a CI job. It signs in with its SPIFFE ID, and a policy gives it access to the project. VMs and sandboxes already have an identity."
      submitLabel={account ? "Try Again" : "Connect Workload"}
      pendingLabel="Connecting…"
      disabled={!isOffered}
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
          disabled={isNamed || mayBeNamed}
          required
        />
      </Field>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="workload-project" label="Project">
          <NativeSelect
            id="workload-project"
            value={isOffered ? projectId : ""}
            onChange={(event) => setProjectId(event.target.value)}
            disabled={!!account}
            required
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
        </Field>
        <Field id="workload-access" label="Access">
          <NativeSelect
            id="workload-access"
            value={access}
            onChange={(event) => setAccess(event.target.value as typeof access)}
            disabled={mayHaveAccess}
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
          {mayHaveAccess
            ? "it may have no access yet."
            : isNamed || mayBeNamed
              ? "it has no access yet."
              : "nothing can use it yet."}
        </p>
      )}
    </FormDialog>
  );
}

/** Whether a request may have worked although it failed: no answer, or a gateway's. */
function isUnanswered(error: unknown): boolean {
  return !(error instanceof ApiError) || error.status >= 500;
}

/** Creates a policy under the first free name. Names are unique in an organization. */
async function createPolicy(name: string, policy: Omit<AccessPolicyCreateRequest, "name">) {
  const base = name.toLowerCase().replace(/[^a-z0-9]+/g, "-").slice(0, 60).replace(/^-|-$/g, "");
  for (let attempt = 1; ; attempt++) {
    try {
      const suffix = attempt > 1 ? `-${attempt}` : "";
      return await accessPoliciesApi.create({ ...policy, name: base + suffix });
    } catch (error) {
      if (attempt === 9 || !(error instanceof ApiError) || error.status !== 409) throw error;
    }
  }
}

/** The registry keeps an ID that is only a trust domain with a slash at the end. */
function storedSpiffeId(id: string): string {
  return /^spiffe:\/\/[^/]+$/.test(id) ? `${id}/` : id;
}
