"use client";

import type { Dispatch, FormEventHandler, SetStateAction } from "react";
import { MetadataFields, type MetadataDraft } from "@/components/metadata";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { InfoTip } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { cn } from "@/lib/utils";
import type { Agent, Site, SiteStatus } from "@/types/api";
import { SITE_STATUSES, type SiteFormState } from "./site-model";

interface SiteFormDialogProps {
  open: boolean;
  onOpen: () => void;
  onClose: () => void;
  editingSite: Site | null;
  organizationId?: string;
  organizationName?: string;
  metadata: MetadataDraft;
  form: SiteFormState;
  setForm: Dispatch<SetStateAction<SiteFormState>>;
  mutationPending: boolean;
  editableAgents: Agent[];
  currentControllerMissing: boolean;
  onSubmit: FormEventHandler<HTMLFormElement>;
}

export function SiteFormDialog({
  open,
  onOpen,
  onClose,
  editingSite,
  organizationId,
  organizationName,
  metadata,
  form,
  setForm,
  mutationPending,
  editableAgents,
  currentControllerMissing,
  onSubmit,
}: SiteFormDialogProps) {
  const setField = <Key extends keyof SiteFormState>(
    key: Key,
    value: SiteFormState[Key]
  ) => setForm((current) => ({ ...current, [key]: value }));

  return (
    <Dialog open={open} onOpenChange={(nextOpen) => (nextOpen ? onOpen() : onClose())}>
      <DialogContent size={editingSite ? "xl" : "lg"}>
        <DialogHeader>
          <DialogTitle
            info={
              editingSite
                ? undefined
                : `An availability zone${organizationName ? ` in ${organizationName}` : ""} for agents that share one network.`
            }
          >
            {editingSite ? `Edit ${editingSite.name}` : "New site"}
          </DialogTitle>
          {editingSite && (
            <DialogDescription>
              Changes affect the agents and networks in this site.
            </DialogDescription>
          )}
        </DialogHeader>
        <DialogForm
          onSubmit={onSubmit}
          disabled={mutationPending}
          footer={
            <DialogSubmitFooter
              submitLabel={editingSite ? "Save Changes" : "Create Site"}
              pendingLabel={editingSite ? "Saving..." : "Creating..."}
              isPending={mutationPending}
              onCancel={onClose}
            />
          }
        >
          <div className={cn("grid gap-4 sm:grid-cols-2", editingSite && "sm:grid-cols-4")}>
            <Field
              id="site-name"
              label="Name"
              hint={editingSite ? "Can't be changed after creation." : undefined}
            >
              <Input
                id="site-name"
                placeholder="us-east-1"
                value={form.name}
                onChange={(event) => setField("name", event.target.value)}
                disabled={!!editingSite}
              />
            </Field>
            <Field id="site-description" label="Description (optional)">
              <Input
                id="site-description"
                placeholder="Primary east coast zone"
                value={form.description}
                onChange={(event) => setField("description", event.target.value)}
              />
            </Field>
            <Field id="site-status" label="Lifecycle">
              <NativeSelect
                id="site-status"
                value={form.status}
                onChange={(event) => setField("status", event.target.value as SiteStatus)}
              >
                {SITE_STATUSES.map((status) => (
                  <option key={status} value={status}>{status}</option>
                ))}
              </NativeSelect>
            </Field>
            {editingSite && (
              <Field
                id="site-controller"
                label="Network controller"
                hint="Overlay agents in this site."
              >
                <NativeSelect
                  id="site-controller"
                  value={form.networkControllerAgentId}
                  onChange={(event) => setField("networkControllerAgentId", event.target.value)}
                  disabled={editableAgents.length === 0}
                >
                  {!form.networkControllerAgentId && (
                    <option value="" disabled>
                      {editableAgents.length === 0 ? "No eligible agents" : "Select an agent"}
                    </option>
                  )}
                  {currentControllerMissing && editingSite.networkControllerAgentId && (
                    <option value={editingSite.networkControllerAgentId}>
                      Current controller ({editingSite.networkControllerAgentId.slice(0, 8)}…)
                    </option>
                  )}
                  {editableAgents.map((agent) => (
                    <option key={agent.id} value={agent.id}>{agent.name}</option>
                  ))}
                </NativeSelect>
              </Field>
            )}
            <Field id="site-region" label="Region code">
              <Input
                id="site-region"
                placeholder="americas"
                value={form.regionCode}
                onChange={(event) => setField("regionCode", event.target.value)}
              />
            </Field>
            <Field id="site-location" label="Location label">
              <Input
                id="site-location"
                placeholder="Ashburn, VA"
                value={form.locationLabel}
                onChange={(event) => setField("locationLabel", event.target.value)}
              />
            </Field>
            <div className={editingSite ? "contents" : "grid grid-cols-2 gap-4"}>
              <Field id="site-latitude" label="Latitude">
                <Input
                  id="site-latitude"
                  type="number"
                  step="any"
                  min={-90}
                  max={90}
                  placeholder="38.9445"
                  value={form.latitude}
                  onChange={(event) => setField("latitude", event.target.value)}
                />
              </Field>
              <Field id="site-longitude" label="Longitude">
                <Input
                  id="site-longitude"
                  type="number"
                  step="any"
                  min={-180}
                  max={180}
                  placeholder="-77.4558"
                  value={form.longitude}
                  onChange={(event) => setField("longitude", event.target.value)}
                />
              </Field>
            </div>
          </div>
          {editingSite && (
            <fieldset className="space-y-3 rounded-md border px-4 pt-1 pb-4">
              <legend className="flex items-center gap-1.5 px-1 text-sm font-medium">
                Workload resource classes
                <InfoTip label="Workload resource classes">
                  Guaranteed is the default and reserves CPU and memory 1:1. Burstable workloads share host CPUs, and memory too if its ratio is above 1. These settings are for burstable. Not every value you can enter is safe. Changes only affect new and growing workloads.
                </InfoTip>
              </legend>
              <p className="text-xs text-muted-foreground">
                A workload above the memory high threshold slows down, almost to a stop on hosts without swap. Lower it only if you raise the memory ratio.
              </p>
              <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
                {([
                ["cpuAllocationRatio", "CPU allocation ratio", 1, 64, "any"],
                ["memoryAllocationRatio", "Memory allocation ratio", 1, 16, "any"],
                ["cpuWeight", "CPU weight", 1, 10000, 1],
                ["memoryHighPercent", "Memory high (% of grant)", 1, 99, 1],
                ["maxCPUPressure10", "Max CPU PSI (10 s)", 0, 100, "any"],
                ["maxMemoryPressure10", "Max memory PSI (10 s)", 0, 100, "any"],
                ["maxTelemetryAgeSeconds", "Max telemetry age (s)", 15, 300, 1],
              ] as const).map(([key, label, min, max, step]) => (
                  <Field key={key} id={`resource-class-${key}`} label={label}>
                    <Input
                      id={`resource-class-${key}`}
                      type="number"
                      required
                      min={min}
                      max={max}
                      step={step}
                      value={form.burstablePolicy[key]}
                      onChange={(event) =>
                        setForm((current) => ({
                          ...current,
                          burstablePolicy: {
                            ...current.burstablePolicy,
                            [key]: Number(event.target.value),
                          },
                        }))
                      }
                    />
                  </Field>
                ))}
              </div>
            </fieldset>
          )}
          <MetadataFields
            columns
            draft={metadata}
            node={
              editingSite
                ? { type: "site", id: editingSite.id }
                : organizationId
                  ? { type: "organization", id: organizationId }
                  : undefined
            }
            place={organizationId ? { type: "organization", id: organizationId } : undefined}
            labels={editingSite?.labels}
          />
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
