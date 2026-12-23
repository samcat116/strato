import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { volumesApi } from "@/lib/api/volumes";
import type { Volume } from "@/types/api";
import { VolumeIOLimitsDialog } from "./volume-io-limits-dialog";

describe("VolumeIOLimitsDialog", () => {
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it.each([1, 1_000])("keeps a %i-byte throughput cap while the IOPS change", async (bpsTotal) => {
    const setIOLimits = vi.spyOn(volumesApi, "setIOLimits").mockResolvedValue({} as never);
    const volume = { id: "volume-1", name: "data", ioLimits: { bpsTotal } } as Volume;
    render(<VolumeIOLimitsDialog volume={volume} onClose={vi.fn()} onSaved={vi.fn()} />);

    const throughput = screen.getByLabelText<HTMLInputElement>("Throughput (MiB/s)");
    expect(throughput.checkValidity()).toBe(true);
    fireEvent.change(screen.getByLabelText("Operations per second"), {
      target: { value: "500" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save Limits" }));

    await waitFor(() =>
      expect(setIOLimits).toHaveBeenCalledWith(
        "volume-1",
        { iopsTotal: 500, bpsTotal },
        expect.any(String)
      )
    );
  });
});
