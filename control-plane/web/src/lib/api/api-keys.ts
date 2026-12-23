// API key management endpoints

import { api } from "./client";
import type {
  APIKey,
  CreateAPIKeyRequest,
  CreateAPIKeyResponse,
  UpdateAPIKeyRequest,
} from "@/types/api";

export const apiKeysApi = {
  list(signal?: AbortSignal): Promise<APIKey[]> {
    return api.get<APIKey[]>("/api/api-keys", undefined, signal);
  },

  create(data: CreateAPIKeyRequest): Promise<CreateAPIKeyResponse> {
    return api.post<CreateAPIKeyResponse>("/api/api-keys", data);
  },

  update(id: string, data: UpdateAPIKeyRequest): Promise<APIKey> {
    return api.patch<APIKey>(`/api/api-keys/${id}`, data);
  },

  revoke(id: string): Promise<void> {
    return api.delete(`/api/api-keys/${id}`);
  },
};
