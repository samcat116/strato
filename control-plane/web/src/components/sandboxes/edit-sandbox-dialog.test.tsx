import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { sandboxesApi } from "@/lib/api/sandboxes";
import type { Sandbox } from "@/types/api";
import { EditSandboxDialog } from "./edit-sandbox-dialog";

const sandbox = { id: "sandbox-1", name: "ci", ttlSeconds: 600 } as Sandbox;

describe("EditSandboxDialog", () => {
  beforeEach(() => {
    vi.spyOn(sandboxesApi, "update").mockResolvedValue(sandbox as never);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("doesn't restore the old idle TTL when only the name is edited", async () => {
    const dialog = (current: Sandbox) => (
      <EditSandboxDialog sandbox={current} onClose={vi.fn()} onSaved={vi.fn()} />
    );
    const view = render(dialog(sandbox));
    view.rerender(dialog({ ...sandbox, ttlSeconds: 3600 }));

    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "ci-2" } });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() =>
      expect(sandboxesApi.update).toHaveBeenCalledWith("sandbox-1", { name: "ci-2" })
    );
  });
});
