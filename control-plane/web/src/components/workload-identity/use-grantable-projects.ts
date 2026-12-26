import { usePermissions } from "@/lib/hooks";
import type { Project } from "@/lib/api/projects";

/** The projects whose roles the viewer may give out. Someone can hold that on one alone. */
export function useGrantableProjects(projects: Project[]): Project[] {
  const { permissions } = usePermissions(
    projects.map(({ id }) => ({
      key: id,
      action: "iam:setPolicy",
      node: { type: "project" as const, id },
    }))
  );
  return projects.filter(({ id }) => permissions[id]);
}
