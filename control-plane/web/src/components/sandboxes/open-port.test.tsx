import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sandboxesApi } from "@/lib/api/sandboxes";
import { OpenPortDialog } from "./open-port-dialog";
import { SandboxPreviewLauncher } from "./sandbox-preview-launcher";

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  sessionStorage.clear();
});

describe("OpenPortDialog", () => {
  function show(enabled: boolean) {
    vi.spyOn(sandboxesApi, "previewSettings").mockResolvedValue({ enabled, sharedAddress: false });
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    render(
      <QueryClientProvider client={new QueryClient()}>
        <OpenPortDialog sandboxId="sandbox-1" sandboxName="ci" onClose={vi.fn()} />
      </QueryClientProvider>
    );
    return open;
  }

  it("opens the port in a new tab", async () => {
    const open = show(true);
    fireEvent.change(screen.getByLabelText("Port"), { target: { value: "5173" } });
    const button = screen.getByRole("button", { name: "Open in Browser" });
    await waitFor(() => expect(button).toBeEnabled());
    fireEvent.click(button);
    expect(open).toHaveBeenCalledWith(
      "/sandboxes/open?sandbox=sandbox-1&port=5173",
      "_blank",
      "noopener"
    );
  });

  it("offers only the command when there is no address for previews", async () => {
    show(false);
    await screen.findByText(/no web address for previews/);
    expect(screen.getByRole("button", { name: "Open in Browser" })).toBeDisabled();
    fireEvent.change(screen.getByLabelText("Port"), { target: { value: "80" } });
    expect(screen.getByText("strato sandbox forward sandbox-1 8080:80")).toBeInTheDocument();
  });
});

describe("SandboxPreviewLauncher", () => {
  const launcher = <SandboxPreviewLauncher sandboxId="sandbox-1" port={3000} path="/a" />;

  it("asks for the address once and goes there, but not in a loop", async () => {
    const replace = vi.fn();
    vi.stubGlobal("location", { ...window.location, replace });
    const openPreview = vi
      .spyOn(sandboxesApi, "openPreview")
      .mockResolvedValue({ url: "https://p.test/x", origin: "", token: "", expiresAt: "" });

    render(launcher);
    await waitFor(() => expect(replace).toHaveBeenCalledWith("https://p.test/x"));
    expect(openPreview).toHaveBeenCalledExactlyOnceWith("sandbox-1", 3000, "/a");

    cleanup();
    render(launcher);
    expect(await screen.findByRole("alert")).toHaveTextContent("blocking the preview's cookie");
    expect(openPreview).toHaveBeenCalledTimes(1);
  });

  it("says why a preview could not be opened", async () => {
    vi.spyOn(sandboxesApi, "openPreview").mockRejectedValue(new Error("Sandbox not found"));
    render(launcher);
    expect(await screen.findByRole("alert")).toHaveTextContent("Sandbox not found");
  });
});
