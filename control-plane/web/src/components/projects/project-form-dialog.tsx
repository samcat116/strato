"use client";

import { useState } from "react";
import { Plus, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { MetadataFields, useMetadataDraft } from "@/components/metadata";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import {
  useCreateProject,
  useUpdateProject,
} from "@/lib/hooks";
import type { Project } from "@/lib/api/projects";
import type { ProjectFolderOption } from "./project-table-model";
import { toast } from "sonner";

const DEFAULT_ENVIRONMENTS = ["development", "staging", "production"];
const ORGANIZATION_ROOT = "organization-root";

interface ProjectFormDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** Organization the project is created in (create mode only). */
  organizationId: string;
  organizationName: string;
  /** Folders that can be selected as the new project's immediate parent. */
  folderOptions?: ProjectFolderOption[];
  /** When provided, the dialog edits this project instead of creating one. */
  project?: Project | null;
  /** Whether edit mode may move the project to another parent. */
  canChangeLocation?: boolean;
}

export function ProjectFormDialog({
  open,
  onOpenChange,
  organizationId,
  organizationName,
  folderOptions = [],
  project,
  canChangeLocation = false,
}: ProjectFormDialogProps) {
  const isEdit = !!project;
  const locationLocked = isEdit && !canChangeLocation;
  const createProject = useCreateProject(organizationId);
  const updateProject = useUpdateProject();
  const isPending = createProject.isPending || updateProject.isPending;

  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [environments, setEnvironments] = useState<string[]>(
    DEFAULT_ENVIRONMENTS
  );
  const [defaultEnvironment, setDefaultEnvironment] = useState("development");
  const [newEnvironment, setNewEnvironment] = useState("");
  const [location, setLocation] = useState(ORGANIZATION_ROOT);
  const metadata = useMetadataDraft();
  const selectableFolders =
    project?.organizationalUnitId &&
    !folderOptions.some((folder) => folder.id === project.organizationalUnitId)
      ? [
          {
            id: project.organizationalUnitId,
            label: "Current folder",
          },
          ...folderOptions,
        ]
      : folderOptions;

  // Seed form state whenever the dialog opens (or the target project changes),
  // derived during render rather than in an effect to avoid cascading renders.
  // The key is null while closed so reopening always re-seeds.
  const seedKey = open ? project?.id ?? "new" : null;
  const [seededKey, setSeededKey] = useState<string | null>(null);
  if (seedKey !== seededKey) {
    setSeededKey(seedKey);
    if (open) {
      if (project) {
        setName(project.name);
        setDescription(project.description || "");
        setEnvironments(project.environments);
        setDefaultEnvironment(project.defaultEnvironment);
        setLocation(project.organizationalUnitId ?? ORGANIZATION_ROOT);
      } else {
        setName("");
        setDescription("");
        setEnvironments(DEFAULT_ENVIRONMENTS);
        setDefaultEnvironment("development");
        setLocation(ORGANIZATION_ROOT);
        metadata.reset();
      }
      setNewEnvironment("");
    }
  }

  const addEnvironment = () => {
    const value = newEnvironment.trim().toLowerCase();
    if (!value) return;
    if (environments.includes(value)) {
      toast.error(`Environment "${value}" already exists`);
      return;
    }
    setEnvironments((prev) => [...prev, value]);
    setNewEnvironment("");
  };

  const removeEnvironment = (env: string) => {
    if (environments.length <= 1) {
      toast.error("A project must have at least one environment");
      return;
    }
    setEnvironments((prev) => prev.filter((e) => e !== env));
    // Keep the default valid if it was just removed.
    if (defaultEnvironment === env) {
      setDefaultEnvironment(environments.find((e) => e !== env) ?? "");
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    const trimmedName = name.trim();
    if (!trimmedName) {
      toast.error("Project name is required");
      return;
    }
    if (environments.length === 0) {
      toast.error("A project must have at least one environment");
      return;
    }
    if (!environments.includes(defaultEnvironment)) {
      toast.error("The default environment must be one of the environments");
      return;
    }

    try {
      if (project) {
        const originalLocation =
          project.organizationalUnitId ?? ORGANIZATION_ROOT;
        await updateProject.mutateAsync({
          projectId: project.id,
          data: {
            name: trimmedName,
            description,
            environments,
            defaultEnvironment,
            ...(!locationLocked && location !== originalLocation
              ? location === ORGANIZATION_ROOT
                ? { organizationId }
                : { organizationalUnitId: location }
              : {}),
          },
        });
        toast.success("Project updated");
      } else {
        await createProject.mutateAsync({
          name: trimmedName,
          description,
          environments,
          defaultEnvironment,
          organizationalUnitId:
            location === ORGANIZATION_ROOT ? undefined : location,
          ...metadata.changes(),
        });
        toast.success(`Project "${trimmedName}" created`);
      }
      onOpenChange(false);
    } catch (error) {
      toast.error(
        error instanceof Error
          ? error.message
          : `Failed to ${isEdit ? "update" : "create"} project`
      );
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="lg">
        <DialogHeader>
          <DialogTitle
            info={
              isEdit
                ? undefined
                : "Projects organize VMs and images within an organization."
            }
          >
            {isEdit ? "Edit Project" : "Create Project"}
          </DialogTitle>
        </DialogHeader>

        <DialogForm
          onSubmit={handleSubmit}
          disabled={isPending}
          footer={
            <DialogSubmitFooter
              submitLabel={isEdit ? "Save Changes" : "Create Project"}
              pendingLabel={isEdit ? "Saving..." : "Creating..."}
              isPending={isPending}
              onCancel={() => onOpenChange(false)}
            />
          }
        >
          <div className="grid gap-4 sm:grid-cols-2">
            <Field
              id="projectName"
              label="Name"
            >
              <Input
                id="projectName"
                autoFocus
                placeholder="my-project"
                value={name}
                onChange={(e) => setName(e.target.value)}
              />
            </Field>
            <Field
              id="projectDescription"
              label="Description (optional)"
            >
              <Input
                id="projectDescription"
                placeholder="A brief description of the project"
                value={description}
                onChange={(e) => setDescription(e.target.value)}
              />
            </Field>
          </div>
          <Field
            id="projectLocation"
            label="Location"
            hint={
              locationLocked
                ? "To change this, you need to be an organization admin and allowed to transfer the project."
                : undefined
            }
            info="The folder that holds this project, if any."
          >
            <NativeSelect
              id="projectLocation"
              value={location}
              onChange={(e) => setLocation(e.target.value)}
              disabled={locationLocked}
            >
              <option value={ORGANIZATION_ROOT}>
                {organizationName} (organization root)
              </option>
              {selectableFolders.map((folder) => (
                <option key={folder.id} value={folder.id}>
                  {organizationName} / {folder.label}
                </option>
              ))}
            </NativeSelect>
          </Field>
          <div className="grid gap-4 sm:grid-cols-2">
            <Field
              id="newEnvironment"
              label="Environments"
              hint={
                isEdit
                  ? "An environment that VMs use can't be removed."
                  : undefined
              }
            >
              <div className="flex gap-2">
                <Input
                  id="newEnvironment"
                  value={newEnvironment}
                  onChange={(e) => setNewEnvironment(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === "Enter") {
                      e.preventDefault();
                      addEnvironment();
                    }
                  }}
                  placeholder="Add environment"
                />
                <Button
                  type="button"
                  variant="outline"
                  size="icon"
                  onClick={addEnvironment}
                  disabled={!newEnvironment.trim()}
                  aria-label="Add environment"
                >
                  <Plus className="h-4 w-4" />
                </Button>
              </div>
              <div className="flex flex-wrap gap-2">
                {environments.map((env) => (
                  <span
                    key={env}
                    className="inline-flex items-center gap-1 rounded-md bg-muted px-2 py-1 text-sm"
                  >
                    {env}
                    <button
                      type="button"
                      onClick={() => removeEnvironment(env)}
                      disabled={environments.length <= 1}
                      className="text-muted-foreground hover:text-destructive disabled:opacity-40 disabled:hover:text-muted-foreground"
                      aria-label={`Remove ${env}`}
                    >
                      <X className="h-3 w-3" />
                    </button>
                  </span>
                ))}
              </div>
            </Field>
            <Field id="defaultEnvironment" label="Default Environment">
              <NativeSelect
                id="defaultEnvironment"
                value={defaultEnvironment}
                onChange={(e) => setDefaultEnvironment(e.target.value)}
              >
                {environments.map((env) => (
                  <option key={env} value={env}>
                    {env}
                  </option>
                ))}
              </NativeSelect>
            </Field>
          </div>
          {!isEdit && (
            <MetadataFields
              columns
              draft={metadata}
              node={
                location === ORGANIZATION_ROOT
                  ? { type: "organization", id: organizationId }
                  : { type: "organizational_unit", id: location }
              }
              place={{
                type: "organization",
                id: organizationId,
                folderId: location === ORGANIZATION_ROOT ? undefined : location,
              }}
            />
          )}
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
