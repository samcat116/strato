import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import { projectMembersApi } from "@/lib/api/project-members";
import { errorMessage } from "@/lib/errors";
import type { ProjectRole } from "@/types/api";

export function useProjectMembers(projectId: string) {
  return useQuery({
    queryKey: ["project-members", projectId],
    queryFn: ({ signal }) => projectMembersApi.list(projectId, signal),
    enabled: !!projectId,
  });
}

/**
 * One lightweight, non-polling inventory request for project IAM management.
 * VM mutation invalidation still refreshes it because its key starts with
 * `vms`, alongside the ordinary VM queries.
 */
export function useProjectVMPrincipals(projectId: string) {
  return useQuery({
    queryKey: ["vms", "project-principals", projectId],
    queryFn: ({ signal }) => projectMembersApi.listVMPrincipals(projectId, signal),
    enabled: !!projectId,
  });
}

/** The one project binding held by a VM's instance identity. */
export function useVMProjectGrant(vmId: string, enabled = true) {
  return useQuery({
    queryKey: ["vm-project-grant", vmId],
    queryFn: ({ signal }) => projectMembersApi.getVMProjectGrant(vmId, signal),
    select: (response) => response.grant,
    enabled: enabled && !!vmId,
  });
}

function useInvalidateWorkloadGrants(projectId: string) {
  const queryClient = useQueryClient();
  return () =>
    Promise.all([
      queryClient.invalidateQueries({
        queryKey: ["project-members", projectId],
      }),
      queryClient.invalidateQueries({ queryKey: ["vm-project-grant"] }),
      queryClient.invalidateQueries({ queryKey: ["workload-identities"] }),
    ]);
}

export function useSetProjectWorkloadRole(projectId: string) {
  const invalidate = useInvalidateWorkloadGrants(projectId);
  return useMutation({
    mutationFn: ({
      registrationId,
      role,
    }: {
      registrationId: string;
      role: ProjectRole;
    }) => projectMembersApi.grantWorkload(projectId, registrationId, role),
    onSuccess: invalidate,
  });
}

export function useRevokeProjectWorkload(projectId: string) {
  const invalidate = useInvalidateWorkloadGrants(projectId);
  return useMutation({
    mutationFn: (registrationId: string) =>
      projectMembersApi.revokeWorkload(projectId, registrationId),
    onSuccess: invalidate,
  });
}

/** Turns an API error into a project-role-management-friendly message. */
export function projectMemberErrorMessage(
  error: unknown,
  fallback: string
): string {
  return errorMessage(error, fallback, {
    forbidden: "You need the project admin role to manage members.",
  });
}
