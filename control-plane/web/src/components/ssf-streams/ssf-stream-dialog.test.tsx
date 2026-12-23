import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { SSFStream } from "@/types/api";
import { SSFStreamDialog } from "./ssf-stream-dialog";

const { update } = vi.hoisted(() => ({ update: vi.fn() }));

vi.mock("@/lib/hooks/use-ssf-streams", () => ({
  useCreateSSFStream: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useUpdateSSFStream: () => ({ mutateAsync: update, isPending: false }),
  ssfStreamErrorMessage: (error: Error) => error.message,
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

const stream = {
  id: "s-1",
  name: "Okta events",
  description: "Session revocations",
  transmitterURL: "https://idp.example.test",
  deliveryMethod: "push",
  expectedIssuer: "https://idp.example.test",
  expectedAudience: ["https://strato.example.test"],
  eventsRequested: [],
} as unknown as SSFStream;

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("SSFStreamDialog", () => {
  it("sends only the fields that were changed, and never a blank token", async () => {
    update.mockResolvedValue(undefined);
    const onOpenChange = vi.fn();
    render(
      <SSFStreamDialog
        orgId="o-1"
        open
        onOpenChange={onOpenChange}
        stream={stream}
      />
    );
    fireEvent.change(screen.getByLabelText("Description (optional)"), {
      target: { value: "" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() => expect(onOpenChange).toHaveBeenCalledWith(false));
    expect(update).toHaveBeenCalledWith({
      streamId: "s-1",
      data: { description: "" },
    });
  });
});
