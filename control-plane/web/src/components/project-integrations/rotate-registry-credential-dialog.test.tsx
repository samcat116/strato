import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { RotateRegistryCredentialDialog } from "./rotate-registry-credential-dialog";

const { rotate } = vi.hoisted(() => ({ rotate: vi.fn() }));

vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
vi.mock("@/lib/hooks/use-project-integrations", () => ({
  useRotateRegistryCredential: () => ({ mutateAsync: rotate }),
}));

async function rotateWith(values: Record<string, string>) {
  rotate.mockResolvedValue(undefined);
  render(
    <RotateRegistryCredentialDialog
      projectId="p-1"
      credential={{
        id: "c-1",
        projectId: "p-1",
        registry: "ghcr.io",
        username: "robot",
      }}
      onOpenChange={vi.fn()}
    />
  );
  expect(screen.getByLabelText<HTMLInputElement>("New secret").value).toBe("");
  for (const [label, value] of Object.entries(values)) {
    fireEvent.change(screen.getByLabelText(label), { target: { value } });
  }
  fireEvent.click(screen.getByRole("button", { name: "Rotate Credential" }));
  await waitFor(() => expect(rotate).toHaveBeenCalled());
  return JSON.parse(JSON.stringify(rotate.mock.calls[0][0]));
}

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("RotateRegistryCredentialDialog", () => {
  it("leaves the username out when it is unchanged", async () => {
    expect(await rotateWith({ "New secret": "s3cret" })).toEqual({
      id: "c-1",
      data: { secret: "s3cret" },
    });
  });

  it("sends a new username along with the secret", async () => {
    expect(
      await rotateWith({ "New secret": "s3cret", Username: "robot-2" })
    ).toEqual({ id: "c-1", data: { secret: "s3cret", username: "robot-2" } });
  });
});
