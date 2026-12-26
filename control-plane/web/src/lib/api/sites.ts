// Site (availability zone) API endpoints

import { api } from "./client";
import { listAllPages } from "./pagination";
import type {
  Agent,
  CephCluster,
  CephProjectAccess,
  ConfigureCephProjectAccessRequest,
  Site,
  CreateManagedCephClusterRequest,
  CreateSiteRequest,
  RegisterCephClusterRequest,
  StoragePool,
  UpdateCephClusterRequest,
  SiteUplink,
  SiteUplinkAddresses,
  UpdateSiteRequest,
  UpdateSiteUplinkRequest,
  UpdateSiteUplinkAddressesRequest,
} from "@/types/api";

export const sitesApi = {
  list(organizationId?: string, signal?: AbortSignal): Promise<Site[]> {
    return listAllPages<Site>(
      "/api/sites",
      organizationId ? { organization_id: organizationId } : {}, signal
    );
  },

  create(data: CreateSiteRequest): Promise<Site> {
    return api.post<Site>("/api/sites", data);
  },

  // PUT is full-replace for descriptive fields; an omitted `status` leaves the
  // current lifecycle unchanged. Callers building an update from an existing
  // Site should echo the fields they want to keep.
  update(id: string, data: UpdateSiteRequest): Promise<Site> {
    return api.put<Site>(`/api/sites/${id}`, data);
  },

  delete(id: string): Promise<void> {
    return api.delete(`/api/sites/${id}`);
  },

  assignAgent(id: string, agentId: string): Promise<Agent> {
    return api.post<Agent>(`/api/sites/${id}/agents/${agentId}`);
  },

  getUplink(id: string, signal?: AbortSignal): Promise<SiteUplink> {
    return api.get<SiteUplink>(`/api/sites/${id}/uplink`, undefined, signal);
  },

  // PUT is full-replace: without a type the settings are removed.
  updateUplink(id: string, data: UpdateSiteUplinkRequest): Promise<SiteUplink> {
    return api.put<SiteUplink>(`/api/sites/${id}/uplink`, data);
  },

  getUplinkAddresses(id: string, signal?: AbortSignal): Promise<SiteUplinkAddresses> {
    return api.get<SiteUplinkAddresses>(`/api/sites/${id}/uplink-addresses`, undefined, signal);
  },

  // PUT is full-replace: an omitted range is removed.
  updateUplinkAddresses(
    id: string,
    data: UpdateSiteUplinkAddressesRequest
  ): Promise<SiteUplinkAddresses> {
    return api.put<SiteUplinkAddresses>(`/api/sites/${id}/uplink-addresses`, data);
  },

  // Returns before the moves are done; the addresses show how far they are.
  moveToUplinkSwitch(id: string): Promise<SiteUplinkAddresses> {
    return api.post<SiteUplinkAddresses>(`/api/sites/${id}/uplink-addresses/move`);
  },

  getCephCluster(id: string, signal?: AbortSignal): Promise<CephCluster> {
    return api.get<CephCluster>(`/api/sites/${id}/ceph-cluster`, undefined, signal);
  },

  registerCephCluster(
    id: string,
    data: RegisterCephClusterRequest
  ): Promise<CephCluster> {
    return api.post<CephCluster>(`/api/sites/${id}/ceph-cluster`, data);
  },

  updateCephCluster(
    id: string,
    data: UpdateCephClusterRequest
  ): Promise<CephCluster> {
    return api.put<CephCluster>(`/api/sites/${id}/ceph-cluster`, data);
  },

  createManagedCephCluster(
    id: string,
    data: CreateManagedCephClusterRequest
  ): Promise<CephCluster> {
    return api.post<CephCluster>(`/api/sites/${id}/ceph-cluster/managed`, data);
  },

  updateStorageController(id: string, agentId: string): Promise<CephCluster> {
    return api.put<CephCluster>(`/api/sites/${id}/ceph-cluster/storage-controller`, {
      storageControllerAgentId: agentId,
    });
  },

  /** @param isLost The host is broken for good, so nothing can be moved off it. */
  removeCephHost(id: string, agentId: string, isLost: boolean): Promise<CephCluster> {
    return api.delete<CephCluster>(
      `/api/sites/${id}/ceph-cluster/hosts/${agentId}${isLost ? "?lost=true" : ""}`
    );
  },

  keepCephHost(id: string, agentId: string): Promise<CephCluster> {
    return api.put<CephCluster>(`/api/sites/${id}/ceph-cluster/hosts/${agentId}`);
  },

  /** @param isReplaced The next disk of the host takes over the OSD's number. */
  removeCephDisk(id: string, osdId: number, isReplaced: boolean): Promise<CephCluster> {
    return api.delete<CephCluster>(
      `/api/sites/${id}/ceph-cluster/osds/${osdId}${isReplaced ? "?replace=true" : ""}`
    );
  },

  keepCephDisk(id: string, osdId: number): Promise<CephCluster> {
    return api.put<CephCluster>(`/api/sites/${id}/ceph-cluster/osds/${osdId}`);
  },

  updateCephReplicaCount(id: string, replicaCount: 1 | 3): Promise<CephCluster> {
    return api.put<CephCluster>(`/api/sites/${id}/ceph-cluster/replica-count`, { replicaCount });
  },

  upgradeCephCluster(id: string, containerImage: string): Promise<CephCluster> {
    return api.put<CephCluster>(`/api/sites/${id}/ceph-cluster/upgrade`, { containerImage });
  },

  stopCephUpgrade(id: string): Promise<CephCluster> {
    return api.delete<CephCluster>(`/api/sites/${id}/ceph-cluster/upgrade`);
  },

  /** @param leaveRunning Confirms that a cluster Strato runs is only forgotten. */
  deleteCephCluster(id: string, leaveRunning = false): Promise<void> {
    return api.delete(
      `/api/sites/${id}/ceph-cluster${leaveRunning ? "?leaveRunning=true" : ""}`
    );
  },

  getCephProjectAccess(
    siteId: string,
    projectId: string,
    signal?: AbortSignal
  ): Promise<CephProjectAccess> {
    return api.get<CephProjectAccess>(
      `/api/sites/${siteId}/ceph-cluster/projects/${projectId}`,
      undefined,
      signal
    );
  },

  configureCephProjectAccess(
    siteId: string,
    projectId: string,
    data: ConfigureCephProjectAccessRequest
  ): Promise<CephProjectAccess> {
    return api.put<CephProjectAccess>(
      `/api/sites/${siteId}/ceph-cluster/projects/${projectId}`,
      data
    );
  },

  /** Strato names the storage pool. */
  grantManagedCephAccess(siteId: string, projectId: string): Promise<CephProjectAccess> {
    return api.put<CephProjectAccess>(
      `/api/sites/${siteId}/ceph-cluster/projects/${projectId}/managed`,
      {}
    );
  },

  deleteCephProjectAccess(
    siteId: string,
    projectId: string,
    cephxRevoked: boolean
  ): Promise<void> {
    return api.delete(
      `/api/sites/${siteId}/ceph-cluster/projects/${projectId}${cephxRevoked ? "?cephxRevoked=true" : ""}`
    );
  },

  listProjectStoragePools(
    projectId: string,
    signal?: AbortSignal
  ): Promise<StoragePool[]> {
    return api.get<StoragePool[]>(
      `/api/projects/${projectId}/storage-pools`,
      undefined,
      signal
    );
  },
};
