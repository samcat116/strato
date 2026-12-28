import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { RunCommand } from "./run-command";
import { api } from "@/lib/api/client";

vi.mock("@/lib/api/client", () => ({ api: { post: vi.fn(), get: vi.fn() } }));
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

function start(kind: "sandbox" | "vm") {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <RunCommand kind={kind} id="guest" name="Test" disabled={false} />
    </QueryClientProvider>
  );
  fireEvent.click(screen.getByRole("button", { name: "Run command" }));
  fireEvent.change(screen.getByLabelText("Command arguments"), {
    target: { value: '["/usr/bin/printf","two words"]' },
  });
  fireEvent.change(screen.getByLabelText(/Working directory/), { target: { value: "/work" } });
  fireEvent.change(screen.getByLabelText(/Environment variables/), {
    target: { value: "MODE=a=b" },
  });
}
const body = {
  command: ["/usr/bin/printf", "two words"],
  env: { MODE: "a=b" },
  workingDir: "/work",
};

it("polls a recorded VM command and shows partial output even when it fails", async () => {
  vi.mocked(api.post).mockResolvedValue({ id: "op", status: "pending" });
  vi.mocked(api.get).mockResolvedValue({
    id: "op",
    status: "failed",
    error: "Disconnected",
    result: { stdout: "partial", stderr: "reason", truncated: true },
  });
  start("vm");
  fireEvent.click(screen.getByRole("button", { name: "Run" }));
  await waitFor(() => expect(api.get).toHaveBeenCalledWith("/api/operations/op"));
  expect(api.post).toHaveBeenCalledExactlyOnceWith("/api/vms/guest/actions/run", body);
  expect(await screen.findByText("partial")).toBeVisible();
  expect(screen.getByText("Disconnected")).toBeVisible();
  expect(screen.getByText(/Output truncated/)).toBeVisible();
});
it("shows timeouts and honors the sandbox capture limits", async () => {
  vi.mocked(api.post).mockResolvedValue({
    sessionId: "s",
    timedOut: true,
    stdout: "",
    stderr: "failure",
    truncated: false,
  });
  start("sandbox");
  fireEvent.change(screen.getByLabelText(/Timeout/), { target: { value: "23" } });
  fireEvent.change(screen.getByLabelText(/Output limit/), { target: { value: "4000" } });
  fireEvent.click(screen.getByRole("button", { name: "Run" }));
  expect(await screen.findByText("Timed out")).toBeVisible();
  expect(screen.getByText("failure")).toBeVisible();
  expect(api.post).toHaveBeenCalledExactlyOnceWith("/api/sandboxes/guest/exec/run", {
    ...body,
    timeoutSeconds: 23,
    maxOutputBytes: 4000,
  });
});
