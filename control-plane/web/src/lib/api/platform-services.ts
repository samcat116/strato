import { api } from "./client";
import { listAllPages } from "./pagination";
import type { components } from "@/types/openapi";
import type { Page } from "@/types/api";

type Schema<Name extends keyof components["schemas"]> = components["schemas"][Name];

export type FloatingIPPool = Schema<"FloatingIPPool">;
export type CreateFloatingIPPoolRequest = Schema<"CreateFloatingIPPoolRequest">;
export type UpdateFloatingIPPoolRequest = Schema<"UpdateFloatingIPPoolRequest">;
export type FloatingIP = Schema<"FloatingIP">;
export type AttachFloatingIPRequest = Schema<"AttachFloatingIPRequest">;
export type CreateFloatingIPRequest = Schema<"CreateFloatingIPRequest">;
export type DNSZone = Schema<"DNSZone">;
export type CreateDNSZoneRequest = Schema<"CreateDNSZoneRequest">;
export type UpdateDNSZoneRequest = Schema<"UpdateDNSZoneRequest">;
export type AssembledDNSZone = Schema<"AssembledDNSZone">;
export type DNSRecord = Schema<"DNSRecord">;
export type CreateDNSRecordRequest = Schema<"CreateDNSRecordRequest">;
export type UpdateDNSRecordRequest = Schema<"UpdateDNSRecordRequest">;
export type RegistryPullSecret = Schema<"RegistryPullSecret">;
export type CreateRegistryPullSecretRequest = Schema<"CreateRegistryPullSecretRequest">;
export type UpdateRegistryPullSecretRequest = Schema<"UpdateRegistryPullSecretRequest">;
export type ServiceBucketSite = Schema<"ServiceAccountBucketAccess">;
export type ServiceAccount = Schema<"ServiceAccount">;
export type ServiceAccountOIDCTrust = Schema<"ServiceAccountOIDCTrust">;
export type CreateServiceAccountOIDCTrustRequest = Schema<"CreateServiceAccountOIDCTrustRequest">;
export type WorkloadRegistration = Schema<"WorkloadRegistration">;
export type HierarchyValidationReport = Schema<"HierarchyValidationReport">;
export type HierarchyRepairRequest = Schema<"HierarchyRepairRequest">;
export type HierarchyRepairReport = Schema<"HierarchyRepairReport">;
export type IAMDecisionLogEntry = Schema<"IAMDecisionLogEntry">;
export type IAMDecisionSummaryBucket = Schema<"IAMDecisionSummaryBucket">;
export type IAMPolicySetVersion = Schema<"IAMPolicySetVersionResponse">;
export type IAMWhoCanRequest = Schema<"IAMWhoCanRequest">;
export type IAMWhoCanResponse = Schema<"IAMWhoCanResponse">;
export type LoadBalancer = Schema<"LoadBalancer">;
export type CreateLoadBalancerRequest = Schema<"CreateLoadBalancerRequest">;
export type UpdateLoadBalancerRequest = Schema<"UpdateLoadBalancerRequest">;
export type LoadBalancerHealthCheck = Schema<"LoadBalancerHealthCheck">;
export type LoadBalancerListener = Schema<"LoadBalancerListener">;
export type CreateLoadBalancerBackendRequest = Schema<"CreateLoadBalancerBackendRequest">;

export const loadBalancersApi = {
  list: (projectId: string, signal?: AbortSignal) =>
    listAllPages<LoadBalancer>("/api/load-balancers", { project_id: projectId }, signal),
  create: (data: CreateLoadBalancerRequest) =>
    api.post<LoadBalancer>("/api/load-balancers", data),
  update: (id: string, data: UpdateLoadBalancerRequest) =>
    api.put<LoadBalancer>(`/api/load-balancers/${id}`, data),
  delete: (id: string) => api.delete<void>(`/api/load-balancers/${id}`),
  addListener: (id: string, port: number, backendPort: number) =>
    api.post<LoadBalancerListener>(`/api/load-balancers/${id}/listeners`, {
      port,
      backendPort,
    }),
  updateListener: (
    id: string,
    listenerId: string,
    port: number,
    backendPort: number
  ) =>
    api.put<LoadBalancerListener>(
      `/api/load-balancers/${id}/listeners/${listenerId}`,
      { port, backendPort }
    ),
  deleteListener: (id: string, listenerId: string) =>
    api.delete<void>(`/api/load-balancers/${id}/listeners/${listenerId}`),
  addBackend: (
    id: string,
    target: CreateLoadBalancerBackendRequest
  ) => api.post<LoadBalancer["backends"][number]>(`/api/load-balancers/${id}/backends`, target),
  deleteBackend: (id: string, backendId: string) =>
    api.delete<void>(`/api/load-balancers/${id}/backends/${backendId}`),
};

export const floatingIPsApi = {
  listPools: (signal?: AbortSignal) => listAllPages<FloatingIPPool>("/api/floating-ip-pools", {}, signal),
  createPool: (data: CreateFloatingIPPoolRequest) =>
    api.post<FloatingIPPool>("/api/floating-ip-pools", data),
  updatePool: (id: string, data: UpdateFloatingIPPoolRequest) =>
    api.put<FloatingIPPool>(`/api/floating-ip-pools/${id}`, data),
  deletePool: (id: string) => api.delete<void>(`/api/floating-ip-pools/${id}`),
  list: (projectId: string, signal?: AbortSignal) =>
    listAllPages<FloatingIP>("/api/floating-ips", { project_id: projectId }, signal),
  allocate: (data: CreateFloatingIPRequest, key: string) =>
    api.post<FloatingIP>("/api/floating-ips", data, undefined, key),
  release: (id: string) => api.delete<void>(`/api/floating-ips/${id}`),
  attach: (id: string, target: AttachFloatingIPRequest) =>
    api.post<FloatingIP>(`/api/floating-ips/${id}/attach`, target),
  detach: (id: string) => api.post<FloatingIP>(`/api/floating-ips/${id}/detach`),
};

export const dnsApi = {
  listZones: (projectId: string, signal?: AbortSignal) =>
    listAllPages<DNSZone>("/api/dns-zones", { project_id: projectId }, signal),
  getZone: (id: string, signal?: AbortSignal) =>
    api.get<DNSZone>(`/api/dns-zones/${id}`, undefined, signal),
  createZone: (data: CreateDNSZoneRequest) =>
    api.post<DNSZone>("/api/dns-zones", data),
  updateZone: (id: string, data: UpdateDNSZoneRequest) =>
    api.put<DNSZone>(`/api/dns-zones/${id}`, data),
  /** Whether clients outside the overlay may resolve the zone. */
  setInbound: (id: string, enabled: boolean) =>
    api.put<DNSZone>(`/api/dns-zones/${id}/inbound`, { enabled }),
  /** The records resolvers actually serve: authored plus VM-derived. */
  recordSet: (id: string, signal?: AbortSignal) =>
    api.get<AssembledDNSZone>(`/api/dns-zones/${id}/recordset`, undefined, signal),
  deleteZone: (id: string) => api.delete<void>(`/api/dns-zones/${id}`),
  listRecords: (zoneId: string, signal?: AbortSignal) =>
    listAllPages<DNSRecord>(`/api/dns-zones/${zoneId}/records`, {}, signal),
  createRecord: (zoneId: string, data: CreateDNSRecordRequest) =>
    api.post<DNSRecord>(`/api/dns-zones/${zoneId}/records`, data),
  updateRecord: (zoneId: string, id: string, data: UpdateDNSRecordRequest) =>
    api.put<DNSRecord>(`/api/dns-zones/${zoneId}/records/${id}`, data),
  deleteRecord: (zoneId: string, id: string) =>
    api.delete<void>(`/api/dns-zones/${zoneId}/records/${id}`),
  /** With `primary`, also promotes a network that is already attached. */
  attachNetwork: (zoneId: string, networkId: string, primary: boolean) =>
    api.post<DNSZone>(`/api/dns-zones/${zoneId}/networks`, { networkId, primary }),
  detachNetwork: (zoneId: string, networkId: string) =>
    api.delete<void>(`/api/dns-zones/${zoneId}/networks/${networkId}`),
};

export const registryCredentialsApi = {
  list: (projectId: string, signal?: AbortSignal) =>
    api.get<RegistryPullSecret[]>(`/api/projects/${projectId}/registry-credentials`, undefined, signal),
  create: (projectId: string, data: CreateRegistryPullSecretRequest) =>
    api.post<RegistryPullSecret>(`/api/projects/${projectId}/registry-credentials`, data),
  /** Omitted fields keep their stored value. */
  update: (projectId: string, id: string, data: UpdateRegistryPullSecretRequest) =>
    api.put<RegistryPullSecret>(`/api/projects/${projectId}/registry-credentials/${id}`, data),
  delete: (projectId: string, id: string) =>
    api.delete<void>(`/api/projects/${projectId}/registry-credentials/${id}`),
};

export const serviceAccountsApi = {
  list: (projectId: string, signal?: AbortSignal) =>
    api.get<ServiceAccount[]>(`/api/projects/${projectId}/service-accounts`, undefined, signal),
  create: (projectId: string, data: { name: string; description?: string }) =>
    api.post<ServiceAccount>(`/api/projects/${projectId}/service-accounts`, data),
  update: (id: string, data: { description: string }) =>
    api.patch<ServiceAccount>(`/api/service-accounts/${id}`, data),
  delete: (id: string) => api.delete<void>(`/api/service-accounts/${id}`),
  listRegistrations: (id: string, signal?: AbortSignal) =>
    api.get<WorkloadRegistration[]>(`/api/service-accounts/${id}/registrations`, undefined, signal),
  createRegistration: (id: string, spiffeId: string) =>
    api.post<WorkloadRegistration>(`/api/service-accounts/${id}/registrations`, { spiffeId }),
  deleteRegistration: (id: string, registrationId: string) =>
    api.delete<void>(`/api/service-accounts/${id}/registrations/${registrationId}`),
  buckets: (id: string, signal?: AbortSignal) =>
    api.get<ServiceBucketSite[]>(`/api/service-accounts/${id}/buckets`, undefined, signal),
  grantBucket: (id: string, bucketId: string, access: Schema<"ObjectStorageKeyAccess">) =>
    api.put<ServiceBucketSite[]>(`/api/service-accounts/${id}/buckets/${bucketId}`, { access }),
  revokeBucket: (id: string, bucketId: string) =>
    api.delete<ServiceBucketSite[]>(`/api/service-accounts/${id}/buckets/${bucketId}`),
  listOIDCTrusts: (id: string, signal?: AbortSignal) =>
    api.get<ServiceAccountOIDCTrust[]>(`/api/service-accounts/${id}/oidc-trusts`, undefined, signal),
  createOIDCTrust: (id: string, data: CreateServiceAccountOIDCTrustRequest) =>
    api.post<ServiceAccountOIDCTrust>(`/api/service-accounts/${id}/oidc-trusts`, data),
  deleteOIDCTrust: (id: string, trustId: string) =>
    api.delete<void>(`/api/service-accounts/${id}/oidc-trusts/${trustId}`),
};

/** The API says "workload" for a guest too, and tells them apart by whose they are. */
const REGISTRATION_KINDS = {
  workload: { kind: "workload", vmOwned: "false", sandboxOwned: "false" },
  service_account: { kind: "service_account" },
  vm: { vmOwned: "true" },
  sandbox: { sandboxOwned: "true" },
  agent: { kind: "agent" },
} satisfies Record<string, Record<string, string>>;

export type RegistrationKind = keyof typeof REGISTRATION_KINDS;

export interface WorkloadRegistrationFilters {
  kind?: RegistrationKind;
  search?: string;
}

export const workloadRegistrationsApi = {
  create: (request: Schema<"CreateWorkloadRegistrationRequest">) =>
    api.post<WorkloadRegistration>("/api/workload-registrations", request),
  list: (signal?: AbortSignal) => listAllPages<WorkloadRegistration>("/api/workload-registrations", {}, signal),
  page: (
    { kind, search }: WorkloadRegistrationFilters,
    { limit, offset }: { limit: number; offset: number },
    signal?: AbortSignal
  ) =>
    api.get<Page<WorkloadRegistration>>(
      "/api/workload-registrations",
      {
        ...(kind && REGISTRATION_KINDS[kind]),
        ...(search && { search }),
        limit: String(limit),
        offset: String(offset),
      },
      signal
    ),
  delete: (id: string) => api.delete<void>(`/api/workload-registrations/${id}`),
};

export const platformOperationsApi = {
  validateHierarchy: (signal?: AbortSignal) => api.get<HierarchyValidationReport>("/api/hierarchy/validate", undefined, signal),
  repairHierarchy: (data: HierarchyRepairRequest) =>
    api.post<HierarchyRepairReport>("/api/hierarchy/repair", data),
  listDecisionLogs: (limit = 100, signal?: AbortSignal, beforeId?: string) =>
    api.get<IAMDecisionLogEntry[]>(
      "/api/iam/decision-logs",
      { limit: String(limit), ...(beforeId && { beforeId }) },
      signal
    ),
  decisionSummary: (sinceHours = 24, signal?: AbortSignal) =>
    api.get<IAMDecisionSummaryBucket[]>("/api/iam/decision-logs/summary", {
      sinceHours: String(sinceHours),
    }, signal),
  policySetVersion: (signal?: AbortSignal) =>
    api.get<IAMPolicySetVersion>("/api/iam/policy-set/version", undefined, signal),
  whoCan: (data: IAMWhoCanRequest) =>
    api.post<IAMWhoCanResponse>("/api/authorization/who-can", data),
};
