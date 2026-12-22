import { useQuery } from "@tanstack/react-query";
import { foldersApi } from "@/lib/api/folders";
import type { CreateFolderRequest, UpdateFolderRequest } from "@/types/api";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

// Folders are read through the hierarchy. Moving one also changes what is
// inherited below it, so cached permission checks go stale with it.
const folderKeys = () => [["hierarchy"], ["projects"], ["permissions"]];

export function useFolderMembers(
  organizationId: string,
  folderId: string,
  enabled = true
) {
  return useQuery({
    queryKey: ["folder-members", folderId],
    queryFn: ({ signal }) =>
      foldersApi.listMembers(organizationId, folderId, signal),
    enabled: enabled && !!organizationId && !!folderId,
  });
}

export function useCreateFolder(organizationId: string) {
  return useInvalidatingMutation(
    (data: CreateFolderRequest) => foldersApi.create(organizationId, data),
    folderKeys
  );
}

export function useUpdateFolder(organizationId: string) {
  return useInvalidatingMutation(
    ({ folderId, data }: { folderId: string; data: UpdateFolderRequest }) =>
      foldersApi.update(organizationId, folderId, data),
    folderKeys
  );
}

export function useMoveFolder(organizationId: string) {
  return useInvalidatingMutation(
    ({ folderId, parentId }: { folderId: string; parentId: string | null }) =>
      foldersApi.move(organizationId, folderId, parentId),
    folderKeys
  );
}

export function useDeleteFolder(organizationId: string) {
  return useInvalidatingMutation(
    (folderId: string) => foldersApi.delete(organizationId, folderId),
    folderKeys
  );
}
