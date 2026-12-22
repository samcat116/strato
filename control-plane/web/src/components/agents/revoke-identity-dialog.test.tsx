import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { ApiError } from "@/lib/api/client";
import { RevokeIdentityDialog } from "./revoke-identity-dialog";

afterEach(cleanup);

describe("RevokeIdentityDialog", () => {
  it("offers to skip identity revocation only after the server refuses", async () => {
    const onRevoke = vi
      .fn<(skip: boolean) => Promise<void>>()
      .mockRejectedValueOnce(new ApiError(503, "Retry with ?skipSpireDeprovision=true"))
      .mockResolvedValueOnce();
    const onClose = vi.fn();
    render(
      <RevokeIdentityDialog
        title="Remove hv-01?"
        description=""
        submitLabel="Remove Agent"
        successMessage="Removed"
        errorFallback="Failed"
        onRevoke={onRevoke}
        onClose={onClose}
      />
    );
    expect(screen.queryByRole("checkbox")).toBeNull();

    fireEvent.click(screen.getByRole("button", { name: "Remove Agent" }));
    const skip = await screen.findByRole("checkbox");
    expect(onRevoke).toHaveBeenLastCalledWith(false);
    expect(onClose).not.toHaveBeenCalled();

    fireEvent.click(skip);
    fireEvent.click(screen.getByRole("button", { name: "Remove Agent" }));
    await waitFor(() => expect(onClose).toHaveBeenCalled());
    expect(onRevoke).toHaveBeenLastCalledWith(true);
  });
});
