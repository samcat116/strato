import { Field } from "@/components/ui/field";
import { NativeSelect } from "@/components/ui/native-select";
import type { Project } from "@/lib/api/projects";

type EnvironmentProject =
  | Pick<Project, "id" | "environments" | "defaultEnvironment">
  | null
  | undefined;

/** An environment picked for one project; another may reuse its name. */
export interface EnvironmentChoice {
  projectId: string;
  name: string;
}

/**
 * The environment to create something in. A choice left over from another
 * project falls back to this project's default.
 */
export function selectedEnvironment(
  project: EnvironmentProject,
  choice: EnvironmentChoice | null
): string | undefined {
  if (!project) return undefined;
  return choice?.projectId === project.id &&
    project.environments.includes(choice.name)
    ? choice.name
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
  project: EnvironmentProject;
  value: EnvironmentChoice | null;
  onChange: (environment: EnvironmentChoice) => void;
  hint?: string;
}) {
  return (
    <Field id={id} label="Environment" hint={hint}>
      <NativeSelect
        id={id}
        value={selectedEnvironment(project, value) ?? ""}
        onChange={(event) =>
          project && onChange({ projectId: project.id, name: event.target.value })
        }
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
