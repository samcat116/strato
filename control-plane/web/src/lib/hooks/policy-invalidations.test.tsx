import { act, renderHook } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { ReactNode } from "react";
import { expect, it, vi } from "vitest";

import { useCreateAccessPolicy } from "./use-access-policies";
import { useAddGroupMembers } from "./use-groups";

vi.mock("@/providers", () => ({ useAuth: () => ({ refresh: vi.fn() }) }));
vi.mock("@/lib/api/access-policies", () => ({ accessPoliciesApi: { create: vi.fn(async () => ({})) } }));
vi.mock("@/lib/api/groups", () => ({ groupsApi: { addMembers: vi.fn(async () => undefined) } }));

/** Runs a change and returns which of these cached lists it marks as stale. */
async function staleAfter<T>(
  useChange: () => { mutateAsync: (variables: T) => Promise<unknown> },
  variables: T,
  lists: string[]
) {
  const client = new QueryClient();
  for (const list of lists) client.setQueryData([list, "org"], []);
  const wrapper = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={client}>{children}</QueryClientProvider>
  );
  const { result } = renderHook(useChange, { wrapper });
  await act(() => result.current.mutateAsync(variables));
  return lists.filter((list) => client.getQueryState([list, "org"])?.isInvalidated);
}

it("reloads label locks and identities after a policy change", async () => {
  const lists = ["access-policies", "label-keys", "label-locks", "own-labels", "workload-identities"];
  const policy = {} as Parameters<ReturnType<typeof useCreateAccessPolicy>["mutateAsync"]>[0];
  expect(await staleAfter(useCreateAccessPolicy, policy, lists)).toEqual(lists);
});

it("reloads the members' labels and access after a change of who is in a group", async () => {
  const lists = ["organization-groups", "organization-members", "access-policies", "workload-identities"];
  expect(await staleAfter(() => useAddGroupMembers("org", "group"), ["user"], lists)).toEqual(lists);
});
