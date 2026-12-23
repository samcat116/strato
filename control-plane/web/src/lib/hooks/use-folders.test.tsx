import { act, renderHook } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { ReactNode } from "react";

import { api } from "@/lib/api/client";
import {
  useCreateFolder,
  useDeleteFolder,
  useMoveFolder,
  useUpdateFolder,
} from "./use-folders";

vi.mock("@/lib/api/client", () => ({
  api: { get: vi.fn(), post: vi.fn(), put: vi.fn(), delete: vi.fn() },
}));

const OUS = "/api/organizations/org/ous";

/** Runs one folder change and returns the query keys it marks as stale. */
async function change<T>(
  useChange: (organizationId: string) => { mutateAsync: (variables: T) => Promise<unknown> },
  variables: T
) {
  const client = new QueryClient();
  const invalidate = vi.spyOn(client, "invalidateQueries");
  const wrapper = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={client}>{children}</QueryClientProvider>
  );
  const { result } = renderHook(() => useChange("org"), { wrapper });
  await act(() => result.current.mutateAsync(variables));
  return invalidate.mock.calls.map(([options]) => options?.queryKey?.[0]);
}

describe("folder changes", () => {
  beforeEach(() => vi.clearAllMocks());

  it("creates a folder and reloads the tree", async () => {
    const data = { name: "Platform", description: "", parentOuId: "engineering" };

    // A new folder also changes which projects and rights are inherited.
    expect(await change(useCreateFolder, data)).toEqual(["hierarchy", "projects", "permissions"]);
    expect(api.post).toHaveBeenCalledWith(OUS, data);
  });

  it("sends only the edited fields to the edited folder", async () => {
    const stale = await change(useUpdateFolder, { folderId: "f", data: { name: "Renamed" } });

    expect(api.put).toHaveBeenCalledWith(`${OUS}/f`, { name: "Renamed" });
    expect(stale).toContain("hierarchy");
  });

  it("moves a folder to the top level with a null parent", async () => {
    const stale = await change(useMoveFolder, { folderId: "f", parentId: null });

    expect(api.post).toHaveBeenCalledWith(`${OUS}/f/move`, { newParentOuId: null });
    // Moving changes which roles the folder inherits.
    expect(stale).toContain("permissions");
  });

  it("deletes a folder", async () => {
    const stale = await change(useDeleteFolder, "f");

    expect(api.delete).toHaveBeenCalledWith(`${OUS}/f`);
    expect(stale).toContain("hierarchy");
  });
});
