import { useQuery } from "@tanstack/react-query";
import {
  registryCredentialsApi,
  serviceAccountsApi,
  type CreateRegistryPullSecretRequest,
  type ServiceAccount,
  type UpdateRegistryPullSecretRequest,
} from "@/lib/api/platform-services";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

export function useRegistryCredentials(projectId: string) {
  return useQuery({
    queryKey: ["registry-credentials", { projectId }],
    queryFn: ({ signal }) => registryCredentialsApi.list(projectId, signal),
  });
}

export function useCreateRegistryCredential(projectId: string) {
  return useInvalidatingMutation(
    (data: CreateRegistryPullSecretRequest) =>
      registryCredentialsApi.create(projectId, data),
    () => [["registry-credentials"]]
  );
}

export function useRotateRegistryCredential(projectId: string) {
  return useInvalidatingMutation(
    ({ id, data }: { id: string; data: UpdateRegistryPullSecretRequest }) =>
      registryCredentialsApi.update(projectId, id, data),
    () => [["registry-credentials"]]
  );
}

export function useDeleteRegistryCredential(projectId: string) {
  return useInvalidatingMutation(
    (id: string) => registryCredentialsApi.delete(projectId, id),
    () => [["registry-credentials"]]
  );
}

export function useServiceAccounts(projectId: string) {
  return useQuery({
    queryKey: ["service-accounts", { projectId }],
    queryFn: ({ signal }) => serviceAccountsApi.list(projectId, signal),
    enabled: !!projectId,
  });
}

export function useCreateServiceAccount(projectId: string) {
  return useInvalidatingMutation(
    (data: { name: string; description?: string }) =>
      serviceAccountsApi.create(projectId, data),
    () => [["service-accounts"]]
  );
}

export function useUpdateServiceAccount() {
  return useInvalidatingMutation(
    ({ id, description }: { id: string; description: string }) =>
      serviceAccountsApi.update(id, { description }),
    () => [["service-accounts"]]
  );
}

export function useDeleteServiceAccount() {
  return useInvalidatingMutation(
    (id: string) => serviceAccountsApi.delete(id),
    () => [
      ["service-accounts"],
      ["service-account-registrations"],
      ["workload-identities"],
    ]
  );
}

export type ServiceAccountRole = ServiceAccount["projectRoles"][number];

/** Sets the account's project role, or takes it away when given null. */
export function useSetServiceAccountRole(accountId: string) {
  return useInvalidatingMutation(
    (role: ServiceAccountRole | null): Promise<unknown> =>
      role
        ? serviceAccountsApi.setProjectRole(accountId, role)
        : serviceAccountsApi.clearProjectRole(accountId),
    () => [["service-accounts"], ["workload-identities"], ["access-policies"]]
  );
}

export function useServiceAccountRegistrations(accountId: string) {
  return useQuery({
    queryKey: ["service-account-registrations", accountId],
    queryFn: ({ signal }) =>
      serviceAccountsApi.listRegistrations(accountId, signal),
  });
}

export function useCreateServiceAccountRegistration(accountId: string) {
  return useInvalidatingMutation(
    (spiffeId: string) =>
      serviceAccountsApi.createRegistration(accountId, spiffeId),
    () => [["service-account-registrations", accountId], ["workload-identities"]]
  );
}

export function useDeleteServiceAccountRegistration(accountId: string) {
  return useInvalidatingMutation(
    (registrationId: string) =>
      serviceAccountsApi.deleteRegistration(accountId, registrationId),
    () => [["service-account-registrations", accountId], ["workload-identities"]]
  );
}
