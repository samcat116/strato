import { api } from "./client";
import { listAllPages } from "./pagination";
import type { components } from "@/types/openapi";

type Schema<Name extends keyof components["schemas"]> = components["schemas"][Name];

export type Bucket = Schema<"Bucket">;
export type CreateBucketRequest = Schema<"CreateBucketRequest">;
export type UpdateBucketRequest = Schema<"UpdateBucketRequest">;
/** A project's space on the S3 gateway of a site. */
export type ObjectStorageSpace = Schema<"ObjectStorageAccount">;
export type ObjectStorageKey = Schema<"ObjectStorageKey">;
export type CreateObjectStorageKeyRequest = Schema<"CreateObjectStorageKeyRequest">;
export type RotateObjectStorageKeyRequest = Schema<"RotateObjectStorageKeyRequest">;
/** The buckets that a VM can use without an access key. */
export type VMBucketAccess = Schema<"VMBucketAccess">;
export type ObjectStorageGateway = Schema<"ObjectStorageGateway">;
export type UpsertObjectStorageGatewayRequest = Schema<"UpsertObjectStorageGatewayRequest">;
export type UpsertManagedObjectStorageGatewayRequest =
  Schema<"UpsertManagedObjectStorageGatewayRequest">;
export type ObjectStorageDataLayout = Schema<"ObjectStorageDataLayout">;

export const bucketsApi = {
  list: (projectId: string, signal?: AbortSignal) =>
    listAllPages<Bucket>("/api/buckets", { project_id: projectId }, signal),
  create: (data: CreateBucketRequest) => api.post<Bucket>("/api/buckets", data),
  update: (id: string, data: UpdateBucketRequest) =>
    api.put<Bucket>(`/api/buckets/${id}`, data),
  /** The bucket disappears once the gateway has deleted it. */
  delete: (id: string) => api.delete<Bucket>(`/api/buckets/${id}`),
  empty: (id: string) => api.post<Bucket>(`/api/buckets/${id}/empty`),
};

const space = (projectId: string, siteId: string) =>
  `/api/projects/${projectId}/object-storage/${siteId}`;

export const objectStorageApi = {
  list: (projectId: string, signal?: AbortSignal) =>
    api.get<ObjectStorageSpace[]>(`/api/projects/${projectId}/object-storage`, undefined, signal),
  reserve: (projectId: string, siteId: string, reservedGB: number) =>
    api.put<ObjectStorageSpace>(space(projectId, siteId), { reservedGB }),
  release: (projectId: string, siteId: string) =>
    api.delete<ObjectStorageSpace>(space(projectId, siteId)),
  listKeys: (projectId: string, siteId: string, signal?: AbortSignal) =>
    api.get<ObjectStorageKey[]>(`${space(projectId, siteId)}/keys`, undefined, signal),
  createKey: (projectId: string, siteId: string, data: CreateObjectStorageKeyRequest) =>
    api.post<ObjectStorageKey>(`${space(projectId, siteId)}/keys`, data),
  rotateKey: (key: ObjectStorageKey, data: RotateObjectStorageKeyRequest) =>
    api.post<ObjectStorageKey>(`${space(key.projectId, key.siteId)}/keys/${key.id}/rotate`, data),
  revokeKey: (key: ObjectStorageKey) =>
    api.delete<ObjectStorageKey>(`${space(key.projectId, key.siteId)}/keys/${key.id}`),
};

export const vmBucketsApi = {
  get: (vmId: string, signal?: AbortSignal) =>
    api.get<VMBucketAccess>(`/api/vms/${vmId}/buckets`, undefined, signal),
  set: (vmId: string, bucketId: string, access: VMBucketAccess["buckets"][number]["access"]) =>
    api.put<VMBucketAccess>(`/api/vms/${vmId}/buckets/${bucketId}`, { access }),
  remove: (vmId: string, bucketId: string) =>
    api.delete<VMBucketAccess>(`/api/vms/${vmId}/buckets/${bucketId}`),
};

const gateway = (siteId: string) => `/api/sites/${siteId}/object-storage`;

export const objectStorageGatewaysApi = {
  get: (siteId: string, signal?: AbortSignal) =>
    api.get<ObjectStorageGateway>(gateway(siteId), undefined, signal),
  save: (siteId: string, data: UpsertObjectStorageGatewayRequest) =>
    api.put<ObjectStorageGateway>(gateway(siteId), data),
  /** The site's own Ceph cluster then runs one, which takes a few minutes. */
  saveManaged: (siteId: string, data: UpsertManagedObjectStorageGatewayRequest) =>
    api.put<ObjectStorageGateway>(`${gateway(siteId)}/managed`, data),
  remove: (siteId: string) => api.delete<void>(gateway(siteId)),
};
