import { useQuery } from "@tanstack/react-query";
import {
  registryCredentialsApi,
  serviceAccountsApi,
  type CreateRegistryPullSecretRequest,
  type CreateServiceAccountOIDCTrustRequest,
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
    () => [
      ["service-account-registrations", accountId],
      ["service-account-buckets", accountId],
      ["workload-identities"],
    ]
  );
}

export function useDeleteServiceAccountRegistration(accountId: string) {
  return useInvalidatingMutation(
    (registrationId: string) =>
      serviceAccountsApi.deleteRegistration(accountId, registrationId),
    () => [
      ["service-account-registrations", accountId],
      ["service-account-buckets", accountId],
      ["workload-identities"],
    ]
  );
}

export function useServiceAccountOIDCTrusts(accountId: string) {
  return useQuery({
    queryKey: ["service-account-oidc-trusts", accountId],
    queryFn: ({ signal }) => serviceAccountsApi.listOIDCTrusts(accountId, signal),
  });
}

export function useCreateServiceAccountOIDCTrust(accountId: string) {
  return useInvalidatingMutation(
    (data: CreateServiceAccountOIDCTrustRequest) => serviceAccountsApi.createOIDCTrust(accountId, data),
    () => [["service-account-oidc-trusts", accountId]]
  );
}

export function useDeleteServiceAccountOIDCTrust(accountId: string) {
  return useInvalidatingMutation(
    (trustId: string) => serviceAccountsApi.deleteOIDCTrust(accountId, trustId),
    () => [["service-account-oidc-trusts", accountId]]
  );
}
