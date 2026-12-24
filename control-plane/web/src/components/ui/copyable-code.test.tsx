import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { CopyableCode } from "./copyable-code";

const toast = vi.hoisted(() => ({ success: vi.fn(), error: vi.fn() }));
vi.mock("sonner", () => ({ toast }));

function renderSecret() {
  render(
    <CopyableCode
      label="Your new API key"
      value="sk_secret"
      copyLabel="Copy API key"
      toastMessage="API key copied to clipboard"
    />
  );
  fireEvent.click(screen.getByRole("button", { name: "Copy API key" }));
}

describe("CopyableCode", () => {
  afterEach(() => {
    cleanup();
    vi.unstubAllGlobals();
  });

  it("copies the value it shows", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    renderSecret();

    expect(screen.getByText("sk_secret")).toBeInTheDocument();
    await waitFor(() =>
      expect(toast.success).toHaveBeenCalledWith("API key copied to clipboard")
    );
    expect(writeText).toHaveBeenCalledWith("sk_secret");
  });

  it("says so when the browser refuses to copy", async () => {
    vi.stubGlobal("navigator", {
      clipboard: { writeText: vi.fn().mockRejectedValue(new Error("denied")) },
    });
    renderSecret();

    await waitFor(() =>
      expect(toast.error).toHaveBeenCalledWith("Failed to copy to clipboard")
    );
  });
});
