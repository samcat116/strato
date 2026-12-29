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

const editor = () => screen.getByLabelText("SSH authorized keys");

it("saves only the keys, as they were typed, even if the VM refreshes meanwhile", async () => {
  const patch = vi.spyOn(vmsApi, "patchMetadata").mockResolvedValue(vm);
  const { rerender } = render(<VMMetadataCard vm={vm} />);
  fireEvent.click(screen.getByRole("button", { name: "Edit SSH Keys" }));
  fireEvent.change(editor(), { target: { value: "ssh-ed25519 CCCC three\n\n" } });

  rerender(
    <VMMetadataCard
      vm={{ ...vm, updatedAt: "2026-01-01T00:00:05Z", sshAuthorizedKeys: ["ssh-ed25519 BBBB two"] } as VM}
    />
  );
  expect(editor()).toHaveValue("ssh-ed25519 CCCC three\n\n");
  fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

  await waitFor(() =>
    expect(patch).toHaveBeenCalledWith("vm-1", { sshAuthorizedKeys: ["ssh-ed25519 CCCC three"] })
  );
});
