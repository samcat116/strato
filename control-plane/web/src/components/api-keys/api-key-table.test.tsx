import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { APIKey } from "@/types/api";
import { APIKeyTable } from "./api-key-table";

const { update } = vi.hoisted(() => ({ update: vi.fn() }));

vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
vi.mock("@/lib/hooks", () => ({
  useRevokeAPIKey: () => ({ mutateAsync: vi.fn() }),
  useUpdateAPIKey: () => ({ mutateAsync: update }),
}));

const key = {
  id: "k-1",
  name: "ci",
  keyPrefix: "st_abc",
  isActive: true,
  restriction: {
    actions: ["vm:read", "volume:*"],
    nodeType: "project",
    nodeId: "00000000-0000-0000-0000-000000000001",
  },
} as APIKey;

function renderKey(changes: Partial<APIKey> = {}) {
  update.mockResolvedValue(undefined);
  render(<APIKeyTable apiKeys={[{ ...key, ...changes }]} isLoading={false} />);
}

async function saved() {
  fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
  await waitFor(() => expect(update).toHaveBeenCalled());
  return update.mock.calls[0][0];
}

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("APIKeyTable", () => {
  it("turns a key off and on without touching anything else", async () => {
    renderKey();
    fireEvent.click(screen.getByRole("button", { name: "Turn ci off" }));
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith({ id: "k-1", data: { isActive: false } })
    );
    cleanup();

    renderKey({ isActive: false });
    expect(screen.getByText("Off")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Turn ci on" }));
    await waitFor(() =>
      expect(update).toHaveBeenLastCalledWith({
        id: "k-1",
        data: { isActive: true },
      })
    );
  });

  it("renames a key and leaves its restriction alone", async () => {
    renderKey();
    fireEvent.click(screen.getByRole("button", { name: "Edit ci" }));
    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "ci-2" } });
    expect(await saved()).toEqual({ id: "k-1", data: { name: "ci-2" } });
  });

  it("starts from the current restriction and can widen it", async () => {
    renderKey();
    fireEvent.click(screen.getByRole("button", { name: "Edit ci" }));
    expect(
      screen.getByLabelText<HTMLInputElement>("Allowed actions").value
    ).toBe("vm:read, volume:*");
    fireEvent.click(screen.getByLabelText(/^Full access/));
    fireEvent.change(screen.getByLabelText("Resource type"), {
      target: { value: "" },
    });
    fireEvent.change(screen.getByLabelText("Resource ID"), {
      target: { value: "" },
    });
    expect(await saved()).toEqual({
      id: "k-1",
      data: { restriction: { actions: ["*"] } },
    });
  });
});
