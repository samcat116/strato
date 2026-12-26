import { usePermissions } from "@/lib/hooks";

/** Which of these projects the viewer may give out roles on. That can be one alone. */
export function useGrantableProjects(projectIds: string[]): Set<string> {
  const { permissions } = usePermissions(
    [...new Set(projectIds)].map((id) => ({
      key: id,
      action: "iam:setPolicy",
      node: { type: "project" as const, id },
    }))
  );
  return new Set(projectIds.filter((id) => permissions[id]));
}
