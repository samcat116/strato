// Folder endpoints. The wire still calls a folder an organizational unit (OU).

import { api } from "./client";
import type {
  CreateFolderRequest,
  Folder,
  FolderMembers,
  UpdateFolderRequest,
} from "@/types/api";

const foldersPath = (organizationId: string) =>
  `/api/organizations/${organizationId}/ous`;

export const foldersApi = {
  create(organizationId: string, data: CreateFolderRequest): Promise<Folder> {
    return api.post(foldersPath(organizationId), data);
  },

  update(
    organizationId: string,
    folderId: string,
    data: UpdateFolderRequest
  ): Promise<Folder> {
    return api.put(`${foldersPath(organizationId)}/${folderId}`, data);
  },

  /** A null parent moves the folder to the top level of the organization. */
  move(
    organizationId: string,
    folderId: string,
    parentId: string | null
  ): Promise<Folder> {
    return api.post(`${foldersPath(organizationId)}/${folderId}/move`, {
      newParentOuId: parentId,
    });
  },

  delete(organizationId: string, folderId: string): Promise<void> {
    return api.delete(`${foldersPath(organizationId)}/${folderId}`);
  },

  listMembers(
    organizationId: string,
    folderId: string,
    signal?: AbortSignal
  ): Promise<FolderMembers> {
    return api.get(
      `${foldersPath(organizationId)}/${folderId}/members`,
      undefined,
      signal
    );
  },
};
