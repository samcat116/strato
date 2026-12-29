"use client";

import { useState } from "react";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import {
  useCreateQuota,
  useUpdateQuota,
  quotaErrorMessage,
  type QuotaCreateTarget,
} from "@/lib/hooks";
import { changedFields } from "@/lib/changed-fields";
import type { HierarchyQuota } from "@/types/api";

interface QuotaDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** Present when creating a new quota. */
  target?: QuotaCreateTarget;
  /** Present when editing an existing quota. */
  quota?: HierarchyQuota;
  /** Human-readable name of the entity the quota applies to. */
  scopeLabel: string;
  /** Environments available when creating a project-scoped quota. */
  environments?: string[];
}

type QuotaForm = {
  name: string;
  maxVCPUs: string;
  maxMemoryGB: string;
  maxStorageGB: string;
  maxVMs: string;
  /** Blank on a new quota means the same as the VM limit. */
  maxSandboxes: string;
  /** Blank means no volume count limit. */
  maxVolumes: string;
  /** Blank means no object storage limit. */
  maxObjectStorageGB: string;
  maxNetworks: string;
  environment: string;
  isEnabled: boolean;
};

const emptyForm: QuotaForm = {
  name: "",
  maxVCPUs: "8",
  maxMemoryGB: "16",
  maxStorageGB: "100",
  maxVMs: "10",
  maxSandboxes: "",
  maxVolumes: "",
  maxObjectStorageGB: "",
  maxNetworks: "5",
  environment: "",
  isEnabled: true,
};

function formFromQuota(quota: HierarchyQuota | undefined): QuotaForm {
  if (!quota) return emptyForm;
  // Swift omits nil optional fields when encoding, while older payloads may
  // still carry an explicit null. Normalize both wire shapes to the form's
  // blank "unlimited" value.
  const maxVolumes = quota.limits.maxVolumes ?? null;
  return {
    name: quota.name,
    maxVCPUs: String(quota.limits.maxVCPUs),
    maxMemoryGB: String(quota.limits.maxMemoryGB),
    maxStorageGB: String(quota.limits.maxStorageGB),
    maxVMs: String(quota.limits.maxVMs),
    maxSandboxes: String(quota.limits.maxSandboxes),
    maxVolumes: maxVolumes === null ? "" : String(maxVolumes),
    maxObjectStorageGB: String(quota.limits.maxObjectStorageGB ?? ""),
    maxNetworks: String(quota.limits.maxNetworks),
    environment: quota.environment ?? "",
    isEnabled: quota.isEnabled,
  };
}

/** The limits as the API takes them. Throws with what to fix if one is invalid. */
function validateQuota(form: QuotaForm, isProjectWide: boolean, isEdit: boolean) {
  const name = form.name.trim();
  if (!name) throw new Error("Please enter a quota name");

  const maxVCPUs = parseInt(form.maxVCPUs, 10);
  const maxVMs = parseInt(form.maxVMs, 10);
  const maxMemoryGB = parseFloat(form.maxMemoryGB);
  const maxStorageGB = parseFloat(form.maxStorageGB);
  // An environment's quota can't limit networks and object storage, which belong
  // to the project.
  const maxNetworks = isProjectWide ? parseInt(form.maxNetworks, 10) : undefined;
  if (
    !(maxVCPUs >= 1) ||
    !(maxVMs >= 1) ||
    !(maxMemoryGB > 0) ||
    !(maxStorageGB > 0) ||
    (maxNetworks !== undefined && !(maxNetworks >= 1))
  ) {
    throw new Error("All limits must be positive numbers");
  }

  const sandboxes = form.maxSandboxes.trim();
  const maxSandboxes = sandboxes === "" ? undefined : parseInt(sandboxes, 10);
  if (maxSandboxes === undefined ? isEdit : !(maxSandboxes >= 1)) {
    throw new Error(
      isEdit
        ? "The sandbox limit must be a positive number"
        : "The sandbox limit must be a positive number, or blank to match the VM limit"
    );
  }

  const volumes = form.maxVolumes.trim();
  const maxVolumes = volumes === "" ? undefined : parseInt(volumes, 10);
  if (maxVolumes !== undefined && !(maxVolumes >= 1)) {
    throw new Error(
      "The volume limit must be a positive number, or blank for no limit"
    );
  }

  const objectStorage = isProjectWide ? form.maxObjectStorageGB.trim() : "";
  const maxObjectStorageGB = objectStorage === "" ? undefined : parseFloat(objectStorage);
  if (maxObjectStorageGB !== undefined && !(maxObjectStorageGB > 0)) {
    throw new Error(
      "The object storage limit must be a positive number, or blank for no limit"
    );
  }

  return {
    name,
    maxVCPUs,
    maxMemoryGB,
    maxStorageGB,
    maxVMs,
    maxSandboxes,
    maxVolumes,
    maxObjectStorageGB,
    isEnabled: form.isEnabled,
    ...(maxNetworks !== undefined && { maxNetworks }),
  };
}

export function QuotaDialog({
  open,
  onOpenChange,
  target,
  quota,
  scopeLabel,
  environments,
}: QuotaDialogProps) {
  const isEdit = !!quota;
  // The form is seeded once from props; the parent remounts this dialog (via
  // `key`) whenever the target quota changes, so no syncing effect is needed.
  const [form, setForm] = useState<QuotaForm>(() => formFromQuota(quota));
  // What an edit started from, so that saving sends only the user's changes.
  const [initial] = useState(form);
  const createQuota = useCreateQuota();
  const updateQuota = useUpdateQuota();

  const isProjectScope = target?.scope === "project";
  const showEnvironment =
    !isEdit && isProjectScope && (environments?.length ?? 0) > 0;
  const isEnvironmentScoped = isEdit
    ? quota?.environment != null
    : showEnvironment && form.environment !== "";

  const save = async () => {
    const data = validateQuota(form, !isEnvironmentScoped, isEdit);
    if (isEdit) {
      if (!quota?.id) throw new Error("This quota can't be edited");
      const changed = changedFields(initial, form);
      await updateQuota.mutateAsync({
        quotaId: quota.id,
        data: {
          ...(Object.fromEntries(
            Object.entries(data).filter(([key]) => key in changed)
          ) as Partial<typeof data>),
          // Blank means "no limit", which an update has to ask for: `0` is the
          // API's sentinel for removing the limit.
          ...("maxVolumes" in changed && { maxVolumes: data.maxVolumes ?? 0 }),
          ...("maxObjectStorageGB" in changed && {
            maxObjectStorageGB: data.maxObjectStorageGB ?? 0,
          }),
        },
      });
    } else if (target) {
      await createQuota.mutateAsync({
        target,
        data: {
          ...data,
          environment:
            showEnvironment && form.environment ? form.environment : undefined,
        },
      });
    }
  };

  const errorFallback = isEdit
    ? "Failed to update quota"
    : "Failed to create quota";

  const numberField = (
    key: "maxVCPUs" | "maxVMs" | "maxSandboxes" | "maxMemoryGB" | "maxStorageGB" | "maxVolumes" | "maxObjectStorageGB" | "maxNetworks",
    label: string,
    options: { step?: string; placeholder?: string } = {}
  ) => (
    <Field id={key} label={label}>
      <Input
        id={key}
        type="number"
        min="0"
        value={form[key]}
        onChange={(e) => setForm({ ...form, [key]: e.target.value })}
        {...options}
      />
    </Field>
  );

  return (
    <FormDialog
      open={open}
      onOpenChange={onOpenChange}
      title={isEdit ? "Edit Resource Quota" : "Create Resource Quota"}
      description={
        <>
          {isEdit ? "Update limits for" : "Set resource limits for"}{" "}
          <span className="text-foreground">{scopeLabel}</span>
        </>
      }
      submitLabel={isEdit ? "Save Changes" : "Create Quota"}
      pendingLabel={isEdit ? "Saving…" : "Creating…"}
      successMessage={`Quota "${form.name.trim()}" ${isEdit ? "updated" : "created"}`}
      errorFallback={errorFallback}
      onSubmit={() =>
        save().catch((error) => {
          throw new Error(quotaErrorMessage(error, errorFallback));
        })
      }
    >
      <Field id="name" label="Quota Name">
        <Input
          id="name"
          placeholder="default"
          value={form.name}
          onChange={(e) => setForm({ ...form, name: e.target.value })}
        />
      </Field>

      {showEnvironment && (
        <Field id="environment" label="Environment (optional)">
          <NativeSelect
            id="environment"
            value={form.environment}
            onChange={(e) => setForm({ ...form, environment: e.target.value })}
          >
            <option value="">All environments</option>
            {environments?.map((env) => (
              <option key={env} value={env}>
                {env}
              </option>
            ))}
          </NativeSelect>
        </Field>
      )}

      <div className="grid grid-cols-2 gap-4">
        {numberField("maxVCPUs", "Max vCPUs")}
        {numberField("maxVMs", "Max VMs")}
        {numberField("maxSandboxes", isEdit ? "Max Sandboxes" : "Max Sandboxes (optional)", {
          placeholder: isEdit ? undefined : `${form.maxVMs} (the VM limit)`,
        })}
        {numberField("maxMemoryGB", "Max Memory (GiB)", { step: "0.5" })}
        {numberField("maxStorageGB", "Max Storage (GiB)", { step: "0.5" })}
        {numberField("maxVolumes", "Max Volumes (optional)", {
          placeholder: "No limit",
        })}
        {!isEnvironmentScoped && numberField("maxNetworks", "Max Networks")}
        {!isEnvironmentScoped &&
          numberField("maxObjectStorageGB", "Max Object Storage (GiB, optional)", {
            step: "0.5",
            placeholder: "No limit",
          })}
      </div>

      <CheckboxField
        id="quotaEnabled"
        label="Enforce this quota"
        checked={form.isEnabled}
        onCheckedChange={(isEnabled) => setForm({ ...form, isEnabled })}
      />
    </FormDialog>
  );
}
