"use client";

import { useState } from "react";
import {
  EnvironmentField,
  selectedEnvironment,
  type EnvironmentChoice,
} from "@/components/projects/environment-field";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { networkLabel } from "@/lib/network-label";
import Link from "next/link";
import { AlertTriangle } from "lucide-react";
import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { InfoTip } from "@/components/ui/info-tip";
import { WorkloadResourceClassField } from "@/components/ui/workload-resource-class-field";
import { Field } from "@/components/ui/field";
import { Input, noAutofill } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { Textarea } from "@/components/ui/textarea";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { parseEnv } from "@/lib/env-lines";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { useNetworks } from "@/lib/hooks/use-networks";
import { useSecurityGroups } from "@/lib/hooks/use-security-groups";
import { useProjectContext, NO_PROJECT_DESCRIPTION } from "@/providers";
import { toast } from "sonner";
import { MAX_SECURITY_GROUPS_PER_NIC } from "@/types/api";
import type { WorkloadResourceClassReference } from "@/types/api";

interface CreateSandboxDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onCreated?: () => void;
}

const EMPTY_FORM = {
  name: "",
  environment: null as EnvironmentChoice | null,
  startProject: "",
  resourceClass: null as WorkloadResourceClassReference | null,
  image: "",
  cpus: "1",
  memory: "1",
  disk: "",
  entrypoint: "",
  cmd: "",
  env: "",
  workingDir: "",
  ttlSeconds: "",
  // "" means no network, which for a sandbox is a legitimate outcome rather
  // than an unfilled field — unlike VM create, where a network is required.
  networkId: "",
};

/** Splits a command-line-style string into argv, dropping empty tokens. */
function parseArgv(value: string): string[] | undefined {
  const parts = value.trim().split(/\s+/).filter(Boolean);
  return parts.length > 0 ? parts : undefined;
}

export function CreateSandboxDialog({
  open,
  onOpenChange,
  onCreated,
}: CreateSandboxDialogProps) {
  const { isLoading, run } = useAcceptedMutation();
  const [quotaError, setQuotaError] = useState<string | null>(null);
  const [formData, setFormData] = useState(EMPTY_FORM);
  const [securityGroupIds, setSecurityGroupIds] = useState<string[]>([]);
  const metadata = useMetadataDraft();

  // The sandbox is created in the project selected in the header switcher.
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;

  const { permissions } = usePermissions(
    projectId
      ? [{ key: "start", action: "sandbox:start", node: { type: "project", id: projectId } }]
      : []
  );
  const start = !!projectId && permissions.start && formData.startProject === projectId;
  const { data: networks = [] } = useNetworks(projectId);
  const { data: securityGroups = [], isError: securityGroupsFailed } =
    useSecurityGroups(projectId);

  const toggleSecurityGroup = (id: string) => {
    setSecurityGroupIds((prev) =>
      prev.includes(id) ? prev.filter((g) => g !== id) : [...prev, id]
    );
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    // Required: there is no default project to fall back to (issue #1059).
    // Without this the body would go out with the key dropped by
    // JSON.stringify and come back a 400 the user cannot act on.
    if (!projectId) {
      toast.error("Select a project first");
      return;
    }

    if (!formData.name.trim()) {
      toast.error("Please enter a sandbox name");
      return;
    }
    if (!formData.image.trim()) {
      toast.error("Please enter an OCI image reference");
      return;
    }

    const changes = metadata.checkedChanges();
    if (!changes) return;

    setQuotaError(null);
    const GB = 1024 * 1024 * 1024; // 1 GiB in bytes; the API takes bytes
    const env = parseEnv(formData.env);
    const ttl = parseInt(formData.ttlSeconds, 10);
    const disk = parseInt(formData.disk, 10);
    const payload = {
      ...(formData.resourceClass ? { resourceClass: formData.resourceClass } : {}),
      name: formData.name.trim(),
      image: formData.image.trim(),
      projectId,
      environment: selectedEnvironment(currentProject, formData.environment),
      ...(start && { start: true }),
      cpus: parseInt(formData.cpus, 10) || 1,
      memory: (parseInt(formData.memory, 10) || 1) * GB,
      // Without a size the server picks its default, and older hosts, which
      // can't set one, can still take the sandbox.
      ...(disk > 0 ? { disk: disk * GB } : {}),
      entrypoint: parseArgv(formData.entrypoint),
      cmd: parseArgv(formData.cmd),
      ...(Object.keys(env).length > 0 ? { env } : {}),
      workingDir: formData.workingDir.trim() || undefined,
      ...(Number.isFinite(ttl) && ttl > 0 ? { ttlSeconds: ttl } : {}),
      // Both omitted without a network: the server rejects
      // `securityGroupIds` with no NIC to attach them to, and omitting them
      // *with* a network means the project's default group rather than none.
      ...(formData.networkId
        ? {
            networkId: formData.networkId,
            ...(securityGroupIds.length > 0 ? { securityGroupIds } : {}),
          }
        : {}),
      ...changes,
    };
    // Creation is asynchronous: the server accepts the request and returns
    // the sandbox with the generation it is converging on, which the
    // MutationWatcher follows and reports on completion.
    await run({
      intentKey: JSON.stringify(["POST", "/api/sandboxes", payload]),
      request: (idempotencyKey) => sandboxesApi.create(payload, idempotencyKey),
      watch: {
        kind: "create",
        resourceKind: "sandbox",
        resourceName: formData.name.trim(),
      },
      errorMessage: "Failed to create sandbox",
      successMessage: `Creating sandbox "${formData.name.trim()}"`,
      onSuccess: () => {
        onOpenChange(false);
        onCreated?.();
        setFormData(EMPTY_FORM);
        setSecurityGroupIds([]);
        metadata.reset();
        setQuotaError(null);
      },
      // Quota rejections surface inline with a pointer to the quotas page,
      // since resolving them means editing a quota rather than the form.
      onError: (message) => {
        if (/quota/i.test(message)) {
          setQuotaError(message);
          return true;
        }
        return false;
      },
    });
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="xl">
        <DialogHeader>
          <DialogTitle>Create Sandbox</DialogTitle>
          <DialogDescription>
            {currentProject
              ? `Boot a microVM from an OCI image in ${currentProject.name}`
              : NO_PROJECT_DESCRIPTION}
          </DialogDescription>
        </DialogHeader>
        <DialogForm
          onSubmit={handleSubmit}
          disabled={isLoading}
          footer={
            <DialogSubmitFooter
              submitLabel="Create Sandbox"
              pendingLabel="Creating..."
              isPending={isLoading}
              disabled={!projectId}
              onCancel={() => {
                setQuotaError(null);
                onOpenChange(false);
              }}
            />
          }
        >
          {quotaError && (
            <div className="flex items-start gap-2 rounded-md border border-destructive/40 bg-destructive/10 p-3 text-sm text-destructive">
              <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0" />
              <p>
                {quotaError}{" "}
                <Link href="/quotas" className="font-medium underline">
                  Review resource quotas
                </Link>
              </p>
            </div>
          )}
          {/* The sandbox itself on the left; what runs inside it on the right. */}
          <div className="grid gap-x-6 gap-y-4 sm:grid-cols-2">
            <div className="space-y-4">
              <div className="grid gap-3 sm:grid-cols-2">
                <Field id="name" label="Name">
                  <Input
                    id="name"
                    {...noAutofill}
                    autoFocus
                    placeholder="my-sandbox"
                    value={formData.name}
                    onChange={(e) => setFormData({ ...formData, name: e.target.value })}
                  />
                </Field>
                <EnvironmentField
                  id="sandbox-environment"
                  project={currentProject}
                  value={formData.environment}
                  onChange={(environment) => setFormData({ ...formData, environment })}
                />
              </div>
              {permissions.start && (
                <label className="flex items-center gap-2 text-sm">
                  <input
                    type="checkbox"
                    checked={start}
                    onChange={(e) =>
                      setFormData({
                        ...formData,
                        startProject: e.target.checked ? (projectId ?? "") : "",
                      })
                    }
                  />
                  Start after creation
                </label>
              )}
              <div className="grid grid-cols-2 gap-3">
                <Field id="cpus" label="vCPUs">
                  <Input
                    id="cpus"
                    type="number"
                    min="1"
                    placeholder="1"
                    value={formData.cpus}
                    onChange={(e) =>
                      setFormData({ ...formData, cpus: e.target.value })
                    }
                  />
                </Field>
                <Field id="memory" label="Memory (GiB)">
                  <Input
                    id="memory"
                    type="number"
                    min="1"
                    placeholder="1"
                    value={formData.memory}
                    onChange={(e) =>
                      setFormData({ ...formData, memory: e.target.value })
                    }
                  />
                </Field>
                <Field id="disk" label="Disk (GiB)">
                  <Input
                    id="disk"
                    type="number"
                    min="1"
                    max="1024"
                    placeholder="10"
                    value={formData.disk}
                    onChange={(e) =>
                      setFormData({ ...formData, disk: e.target.value })
                    }
                  />
                </Field>
                <Field id="ttlSeconds" label="Idle TTL (sec)">
                  <Input
                    id="ttlSeconds"
                    type="number"
                    min="1"
                    placeholder="None"
                    value={formData.ttlSeconds}
                    onChange={(e) =>
                      setFormData({ ...formData, ttlSeconds: e.target.value })
                    }
                  />
                </Field>
              </div>
              <Field
                id="network"
                label="Network (optional)"
                hint={
                  networks.length === 0
                    ? "This project has no networks yet. The sandbox will be created without an interface."
                    : undefined
                }
                info="On a network, the sandbox gets an address. Without one, it has no network access."
              >
                <NativeSelect
                  id="network"
                  value={formData.networkId}
                  onChange={(e) =>
                    setFormData({ ...formData, networkId: e.target.value })
                  }
                  disabled={networks.length === 0}
                >
                  {/* Not `disabled`, unlike VM create: a sandbox with no
                      interface is a supported outcome, not an unfilled field. */}
                  <option value="">No network</option>
                  {networks
                    .filter((network) => network.id)
                    .map((network) => (
                      <option key={network.id} value={network.id!}>
                        {networkLabel(network)}
                      </option>
                    ))}
                </NativeSelect>
              </Field>
              {formData.networkId && securityGroups.length > 0 && (
                <fieldset className="space-y-2">
                  <legend className="mb-2 flex items-center gap-1.5 text-sm font-medium">
                    Security Groups
                    <InfoTip label="Security Groups">
                      Up to {MAX_SECURITY_GROUPS_PER_NIC} groups. If you choose
                      none, it gets the default group.
                    </InfoTip>
                  </legend>
                  <div className="grid max-h-24 gap-x-3 gap-y-1.5 overflow-y-auto sm:grid-cols-2">
                    {securityGroups.map((group) => {
                      const checked = securityGroupIds.includes(group.id);
                      // Block checking one past the server-enforced per-NIC cap.
                      const atLimit =
                        !checked &&
                        securityGroupIds.length >= MAX_SECURITY_GROUPS_PER_NIC;
                      return (
                        <label
                          key={group.id}
                          title={group.description || undefined}
                          className="flex min-w-0 items-center gap-2 text-sm"
                        >
                          <input
                            type="checkbox"
                            checked={checked}
                            onChange={() => toggleSecurityGroup(group.id)}
                            disabled={atLimit}
                            className="size-4 shrink-0 accent-primary"
                          />
                          <span className="truncate">{group.name}</span>
                        </label>
                      );
                    })}
                  </div>
                </fieldset>
              )}
              {formData.networkId && securityGroupsFailed && (
                // A failed fetch must not read as "this project has no groups":
                // the sandbox would silently land on the default group only.
                <p className="text-xs text-destructive">
                  Failed to load security groups — the sandbox will use the
                  project&apos;s default group. Retry from the Security Groups
                  page.
                </p>
              )}
              <WorkloadResourceClassField
                value={formData.resourceClass}
                onChange={(resourceClass) =>
                  setFormData((current) => ({ ...current, resourceClass }))
                }
                backend="jailedFirecrackerSandbox"
                disabled={isLoading}
              />
            </div>

            <div className="space-y-4">
              <Field id="image" label="OCI Image" info="Private images use the project's registry credentials.">
                <Input
                  id="image"
                  placeholder="ghcr.io/acme/worker:v3"
                  value={formData.image}
                  onChange={(e) =>
                    setFormData({ ...formData, image: e.target.value })
                  }
                  className="font-mono text-xs md:text-xs"
                />
              </Field>
              <div className="grid gap-3 sm:grid-cols-2">
                <Field id="entrypoint" label="Entrypoint (optional)">
                  <Input
                    id="entrypoint"
                    placeholder="Image default"
                    value={formData.entrypoint}
                    onChange={(e) =>
                      setFormData({ ...formData, entrypoint: e.target.value })
                    }
                    className="font-mono text-xs md:text-xs"
                  />
                </Field>
                <Field id="workingDir" label="Working Dir (optional)">
                  <Input
                    id="workingDir"
                    placeholder="/app"
                    value={formData.workingDir}
                    onChange={(e) =>
                      setFormData({ ...formData, workingDir: e.target.value })
                    }
                    className="font-mono text-xs md:text-xs"
                  />
                </Field>
              </div>
              <Field id="cmd" label="Command (optional)" info="Arguments passed to the entrypoint, split on spaces.">
                <Input
                  id="cmd"
                  placeholder="--flag value"
                  value={formData.cmd}
                  onChange={(e) =>
                    setFormData({ ...formData, cmd: e.target.value })
                  }
                  className="font-mono text-xs md:text-xs"
                />
              </Field>
              <Field
                id="env"
                label="Environment variables (optional)"
                info={
                  <>
                    One <code>KEY=value</code> per line. These override the
                    image&apos;s own values.
                  </>
                }
              >
                <Textarea
                  id="env"
                  placeholder={"KEY=value\nOTHER=value"}
                  value={formData.env}
                  onChange={(e) =>
                    setFormData({ ...formData, env: e.target.value })
                  }
                  rows={4}
                  className="resize-none font-mono text-xs md:text-xs"
                />
              </Field>
            </div>
          </div>
          <MetadataFields columns draft={metadata} node={projectNode(projectId)} />
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
