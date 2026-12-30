import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import { groupsApi } from "@/lib/api/groups";
import { errorMessage } from "@/lib/errors";
import type { CreateGroupRequest, GroupMachine, UpdateGroupRequest } from "@/types/api";

export function useGroups(orgId: string) {
  return useQuery({
    queryKey: ["organization-groups", orgId],
    queryFn: ({ signal }) => groupsApi.list(orgId, signal),
    enabled: !!orgId,
  });
}

export function useGroupMembers(orgId: string, groupId: string | undefined) {
  return useQuery({
    queryKey: ["group-members", orgId, groupId],
    queryFn: ({ signal }) =>
      groupId ? groupsApi.listMembers(orgId, groupId, signal) : Promise.resolve([]),
    enabled: !!orgId && !!groupId,
  });
}

export function useCreateGroup(orgId: string) {
  const queryClient = useQueryClient();

  return useMutation({
    mutationFn: (data: CreateGroupRequest) => groupsApi.create(orgId, data),
    onSuccess: () => {
      queryClient.invalidateQueries({
        queryKey: ["organization-groups", orgId],
      });
    },
  });
}

export function useUpdateGroup(orgId: string) {
  const queryClient = useQueryClient();

  return useMutation({
    mutationFn: ({
      groupId,
      data,
    }: {
      groupId: string;
      data: UpdateGroupRequest;
    }) => groupsApi.update(orgId, groupId, data),
    onSuccess: () => {
      queryClient.invalidateQueries({
        queryKey: ["organization-groups", orgId],
      });
    },
  });
}

export function useDeleteGroup(orgId: string) {
  const queryClient = useQueryClient();

  return useMutation({
    mutationFn: (groupId: string) => groupsApi.delete(orgId, groupId),
    onSuccess: () => {
      queryClient.invalidateQueries({
        queryKey: ["organization-groups", orgId],
      });
    },
  });
}

// A bulk request may fail after some members have already changed. Members carry
// the group's labels, and its policies count for them.
function useRefreshMembership(orgId: string, groupId: string) {
  const queryClient = useQueryClient();
  return () =>
    Promise.all([
      queryClient.invalidateQueries({ queryKey: ["group-members", orgId, groupId] }),
      queryClient.invalidateQueries({ queryKey: ["group-machines", orgId, groupId] }),
      queryClient.invalidateQueries({ queryKey: ["organization-groups", orgId] }),
      queryClient.invalidateQueries({ queryKey: ["organization-members", orgId] }),
      queryClient.invalidateQueries({ queryKey: ["access-policies"] }),
      queryClient.invalidateQueries({ queryKey: ["workload-identities"] }),
    ]);
}

export function useAddGroupMembers(orgId: string, groupId: string) {
  const refreshMembership = useRefreshMembership(orgId, groupId);

  return useMutation({
    mutationFn: (userIds: string[]) =>
      groupsApi.addMembers(orgId, groupId, userIds),
    onSettled: refreshMembership,
  });
}

export function useRemoveGroupMember(orgId: string, groupId: string) {
  const refreshMembership = useRefreshMembership(orgId, groupId);

  return useMutation({
    mutationFn: (userId: string | string[]) =>
      Array.isArray(userId)
        ? groupsApi.removeMembers(orgId, groupId, userId)
        : groupsApi.removeMember(orgId, groupId, userId),
    onSettled: refreshMembership,
  });
}

export function useGroupMachines(orgId: string, groupId: string) {
  return useQuery({
    queryKey: ["group-machines", orgId, groupId],
    queryFn: ({ signal }) => groupsApi.listMachines(orgId, groupId, signal),
    enabled: !!orgId && !!groupId,
  });
}

export function useAddGroupMachine(orgId: string, groupId: string) {
  const refreshMembership = useRefreshMembership(orgId, groupId);

  return useMutation({
    mutationFn: (machine: Pick<GroupMachine, "type" | "id">) =>
      groupsApi.addMachines(orgId, groupId, [machine]),
    onSettled: refreshMembership,
  });
}

export function useRemoveGroupMachine(orgId: string, groupId: string) {
  const refreshMembership = useRefreshMembership(orgId, groupId);

  return useMutation({
    mutationFn: (machine: Pick<GroupMachine, "type" | "id">) =>
      groupsApi.removeMachine(orgId, groupId, machine),
    onSettled: refreshMembership,
  });
}

/**
 * Turns an API error into a group-management-friendly message. The backend
 * requires org admin rights for all mutating group operations, so a 403 is
 * surfaced as a clear authorization message rather than a generic failure.
 */
export function groupErrorMessage(error: unknown, fallback: string): string {
  return errorMessage(error, fallback, {
    forbidden: "You need admin rights to manage groups.",
  });
}
