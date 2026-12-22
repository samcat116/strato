import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { floatingIPsApi, type FloatingIPPool } from "@/lib/api/platform-services";
import type { Site } from "@/types/api";
import { FloatingIPPoolDialog } from "./floating-ip-dialogs";
import { FloatingIPPoolTable } from "./floating-ip-pool-table";

const session = vi.hoisted(() => ({ isSystemAdmin: false }));
vi.mock("@/providers", () => ({ useAuth: () => ({ user: session }) }));
vi.mock("@/lib/hooks", () => ({
  usePermissions: () => ({ permissions: {} }),
}));

const pool: FloatingIPPool = {
  id: "pool-1",
  name: "public",
  cidr: "203.0.113.0/29",
  gateway: "203.0.113.1",
  siteId: "site-1",
  allocatedCount: 0,
};
const sites = [
  { id: "site-1", name: "East" },
  { id: "site-2", name: "West" },
] as Site[];

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  session.isSystemAdmin = false;
});

describe("FloatingIPPoolDialog", () => {
  beforeEach(() => {
    vi.spyOn(floatingIPsApi, "updatePool").mockResolvedValue(pool);
  });

  const edit = (visibleSites: Site[]) =>
    render(
      <FloatingIPPoolDialog
        pool={pool}
        sites={visibleSites}
        organizationId="org-1"
        onClose={vi.fn()}
        onSaved={vi.fn()}
      />
    );
  const save = () =>
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

  it("removes the gateway when it is cleared", async () => {
    edit(sites);
    fireEvent.change(screen.getByLabelText("Gateway (optional)"), {
      target: { value: "" },
    });
    save();

    await waitFor(() =>
      expect(floatingIPsApi.updatePool).toHaveBeenCalledWith("pool-1", {
        siteId: "site-1",
        gateway: undefined,
      })
    );
  });

  it("keeps the pool's site when the user can't see that site", async () => {
    edit([sites[1]]);
    expect(screen.getByLabelText("Site")).toHaveDisplayValue("Current site");
    save();

    await waitFor(() =>
      expect(floatingIPsApi.updatePool).toHaveBeenCalledWith("pool-1", {
        siteId: "site-1",
        gateway: "203.0.113.1",
      })
    );
  });
});

describe("FloatingIPPoolTable", () => {
  const show = () =>
    render(
      <FloatingIPPoolTable
        pools={[pool]}
        sites={sites}
        isLoading={false}
        onEdit={vi.fn()}
        onDeleted={vi.fn()}
      />
    );

  it("lets only system administrators manage a pool without an owner", () => {
    show();
    expect(screen.queryByRole("button")).not.toBeInTheDocument();
    cleanup();

    session.isSystemAdmin = true;
    show();
    expect(screen.getByRole("button", { name: "Edit public" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Delete public" })).toBeInTheDocument();
  });
});
