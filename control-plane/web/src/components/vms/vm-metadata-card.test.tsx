import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { vmsApi } from "@/lib/api/vms";
import type { VM } from "@/types/api";
import { VMMetadataCard } from "./vm-metadata-card";

const vm = {
  id: "vm-1",
  name: "web",
  updatedAt: "2026-01-01T00:00:00Z",
  annotations: { environment: "production" },
  sshAuthorizedKeys: ["ssh-ed25519 AAAA one"],
} as unknown as VM;

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it("saves only the list that was edited, even if the VM refreshes meanwhile", async () => {
  const patch = vi.spyOn(vmsApi, "patchMetadata").mockResolvedValue(vm);
  const { rerender } = render(<VMMetadataCard vm={vm} />);
  fireEvent.click(screen.getByRole("button", { name: "Edit Metadata" }));
  fireEvent.change(screen.getByLabelText("Annotation 1 value"), { target: { value: "staging" } });

  rerender(
    <VMMetadataCard
      vm={{ ...vm, updatedAt: "2026-01-01T00:00:05Z", sshAuthorizedKeys: ["ssh-ed25519 BBBB two"] } as VM}
    />
  );
  expect(screen.getByLabelText("Annotation 1 value")).toHaveValue("staging");
  fireEvent.click(screen.getByRole("button", { name: "Save Metadata" }));

  await waitFor(() =>
    expect(patch).toHaveBeenCalledWith("vm-1", { annotations: { environment: "staging" } })
  );
});
