import { Field } from "@/components/ui/field";
import { NativeSelect } from "@/components/ui/native-select";
import type { Project } from "@/lib/api/projects";

/**
 * The environment to create something in. A choice left over from another
 * project falls back to this project's default.
 */
export function selectedEnvironment(
  project: Pick<Project, "environments" | "defaultEnvironment"> | null | undefined,
  choice: string
): string | undefined {
  if (!project) return undefined;
  return project.environments.includes(choice)
    ? choice
    : project.defaultEnvironment;
}

/** Picks which of the project's environments a new resource is charged to. */
export function EnvironmentField({
  id,
  project,
  value,
  onChange,
  hint,
}: {
  id: string;
  project: Pick<Project, "environments" | "defaultEnvironment"> | null | undefined;
  value: string;
  onChange: (environment: string) => void;
  hint?: string;
}) {
  return (
    <Field id={id} label="Environment" hint={hint}>
      <NativeSelect
        id={id}
        value={selectedEnvironment(project, value) ?? ""}
        onChange={(event) => onChange(event.target.value)}
        disabled={!project}
      >
        {project?.environments.map((environment) => (
          <option key={environment} value={environment}>
            {environment}
            {environment === project.defaultEnvironment ? " (default)" : ""}
          </option>
        ))}
      </NativeSelect>
    </Field>
  );
}
