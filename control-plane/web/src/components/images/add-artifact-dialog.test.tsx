import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { imagesApi } from "@/lib/api/images";
import type { Image } from "@/types/api";
import { AddArtifactDialog } from "./add-artifact-dialog";

const image = {
  id: "image-1",
  name: "microvm",
  architecture: "x86_64",
  artifacts: [{ kind: "kernel", filename: "vmlinux-6.1", status: "ready" }],
} as unknown as Image;

function renderDialog() {
  const onOpenChange = vi.fn();
  render(
    <QueryClientProvider client={new QueryClient()}>
      <AddArtifactDialog image={image} projectId="project-1" open onOpenChange={onOpenChange} />
    </QueryClientProvider>
  );
  return onOpenChange;
}

const kind = () => screen.getByLabelText<HTMLSelectElement>("Kind");
const submit = () => screen.getByRole("button", { name: /^(Add|Replace) Artifact$/ });
// Radix tabs open on mouse down.
const openURLTab = () => fireEvent.mouseDown(screen.getByRole("tab", { name: "From URL" }));

describe("AddArtifactDialog", () => {
  beforeEach(() => {
    vi.spyOn(imagesApi, "uploadArtifact").mockResolvedValue(image);
    vi.spyOn(imagesApi, "fetchArtifact").mockResolvedValue(image);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("starts on the first kind the image lacks and uploads the chosen file", async () => {
    const onOpenChange = renderDialog();
    expect(kind().value).toBe("rootfs");
    expect(submit()).toBeDisabled();

    const file = new File(["data"], "rootfs.ext4");
    fireEvent.change(screen.getByLabelText("File"), { target: { files: [file] } });
    fireEvent.click(submit());

    await waitFor(() => expect(onOpenChange).toHaveBeenCalledWith(false));
    expect(imagesApi.uploadArtifact).toHaveBeenCalledWith(
      "project-1", "image-1", "rootfs", file, expect.any(Function)
    );
  });

  it("warns that a kind the image already has will be replaced", () => {
    renderDialog();
    fireEvent.change(kind(), { target: { value: "kernel" } });
    expect(screen.getByText(/This replaces vmlinux-6.1/)).toBeInTheDocument();
    expect(submit()).toHaveTextContent("Replace Artifact");
  });

  it("fetches from a URL and checks the checksum's form first", async () => {
    renderDialog();
    openURLTab();
    fireEvent.change(screen.getByLabelText("URL"), {
      target: { value: "https://images.example.com/rootfs.ext4" },
    });
    const checksum = screen.getByLabelText("SHA-256 Checksum (optional)");
    fireEvent.change(checksum, { target: { value: "abc" } });
    expect(submit()).toBeDisabled();
    fireEvent.change(checksum, { target: { value: "A".repeat(64) } });
    fireEvent.click(submit());

    await waitFor(() =>
      expect(imagesApi.fetchArtifact).toHaveBeenCalledWith("project-1", "image-1", {
        kind: "rootfs",
        sourceURL: "https://images.example.com/rootfs.ext4",
        checksum: "a".repeat(64),
      })
    );
    expect(imagesApi.uploadArtifact).not.toHaveBeenCalled();
  });
});
