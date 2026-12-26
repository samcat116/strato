import { usePermissions } from "@/lib/hooks";

/**
 * Which of these projects the viewer may give out roles on. That can be one alone.
 * Without `iam:readPolicy` the role that a new one would replace stays hidden, so
 * such a project isn't offered.
 */
export function useGrantableProjects(projectIds: string[]): Set<string> {
  const { permissions } = usePermissions(
    [...new Set(projectIds)].flatMap((id) =>
      ["iam:setPolicy", "iam:readPolicy"].map((action) => ({
        key: `${action}:${id}`,
        action,
        node: { type: "project" as const, id },
      }))
    )
  );
  return new Set(
    projectIds.filter(
      (id) => permissions[`iam:setPolicy:${id}`] && permissions[`iam:readPolicy:${id}`]
    )
  );
}
