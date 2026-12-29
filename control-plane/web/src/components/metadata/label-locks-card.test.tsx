import type { ReactNode } from "react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { LabelLocksCard } from ".";

const mocks = vi.hoisted(() => ({
  allowed: true,
  get: vi.fn(),
  post: vi.fn(async () => ({})),
  delete: vi.fn(async () => undefined),
  confirm: vi.fn(async () => true),
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
vi.mock("@/lib/api/client", () => ({
  api: { get: mocks.get, post: mocks.post, delete: mocks.delete },
}));
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: () => ({ permissions: { lock: mocks.allowed } }),
}));
vi.mock("@/providers/confirmation-provider", () => ({ confirmAction: mocks.confirm }));

const lock = (key: string, place: { type: string; id: string; name: string }, canManage: boolean) => ({
  id: `lock-${key}`,
  key,
  place,
  canManage,
});

const show = (ui: ReactNode) =>
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      {ui}
    </QueryClientProvider>
  );

beforeEach(() => {
  mocks.allowed = true;
  mocks.get.mockImplementation(async (path: string) => ({
    items: path.endsWith("/label-keys")
      ? []
      : [
          lock("class", { type: "organization", id: "o-1", name: "Acme" }, false),
          lock("tier", { type: "organizational_unit", id: "f-1", name: "Platform" }, true),
          lock("zone", { type: "organizational_unit", id: "f-2", name: "Labs" }, true),
        ],
  }));
});
afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("LabelLocksCard", () => {
  const folder = { id: "f-1", name: "Platform", ancestorIds: [] };

  it("shows a folder the locks that count there, and unlocks only the viewer's own", async () => {
    show(<LabelLocksCard organizationId="o-1" folder={folder} />);
    expect(await screen.findByText("class")).toBeInTheDocument();
    expect(screen.queryByText("zone")).toBeNull();
    expect(screen.queryByRole("button", { name: "Unlock class" })).toBeNull();

    fireEvent.click(screen.getByRole("button", { name: "Unlock tier" }));
    await waitFor(() =>
      expect(mocks.delete).toHaveBeenCalledWith("/api/organizations/o-1/label-locks/lock-tier")
    );
  });

  it("locks a label at the folder", async () => {
    show(<LabelLocksCard organizationId="o-1" folder={folder} />);
    fireEvent.click(screen.getByRole("button", { name: "Lock Label" }));
    fireEvent.change(screen.getByLabelText("Label Key"), { target: { value: "team" } });
    fireEvent.click(screen.getAllByRole("button", { name: "Lock Label" }).at(-1)!);
    await waitFor(() =>
      expect(mocks.post).toHaveBeenCalledWith("/api/organizations/o-1/label-locks", {
        key: "team",
        folderId: "f-1",
      })
    );
  });

  it("offers nothing to somebody who may not lock labels", async () => {
    mocks.allowed = false;
    show(<LabelLocksCard organizationId="o-1" />);
    expect(await screen.findByText("zone")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Lock Label" })).toBeNull();
  });
});
