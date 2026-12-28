import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { api, apiClient } from "./client";
import { sandboxesApi } from "./sandboxes";

vi.mock("./client", () => ({
  api: { get: vi.fn(), post: vi.fn() },
  apiClient: vi.fn(),
}));
const get = vi.mocked(api.get);
const post = vi.mocked(api.post);

describe("sandbox exec wake", () => {
  beforeEach(() => { vi.useFakeTimers(); get.mockReset(); post.mockReset(); });
  afterEach(() => vi.useRealTimers());

  it("submits a captured command once after a confirmed wake", async () => {
    const body = { command:["/bin/true"], timeoutSeconds:60, maxOutputBytes:512 };
    post.mockResolvedValueOnce({targetGeneration:4}).mockResolvedValueOnce({sessionId:"s",exitCode:0});
    get.mockResolvedValueOnce({status:"Running",conditions:{targetGeneration:4,converged:true}});
    const result = sandboxesApi.runCommand("sandbox",body);
    await vi.advanceTimersByTimeAsync(100);
    await expect(result).resolves.toMatchObject({exitCode:0});
    expect(post).toHaveBeenCalledTimes(2);
    expect(post).toHaveBeenLastCalledWith("/api/sandboxes/sandbox/exec/run", body);
  });

  it("does not repeat an ambiguous command failure", async () => {
    post.mockRejectedValueOnce(new Error("lost connection"));
    await expect(sandboxesApi.runCommand("sandbox",{command:["/bin/true"],timeoutSeconds:10,maxOutputBytes:20})).rejects.toThrow("lost connection");
    expect(post).toHaveBeenCalledOnce();
  });

  it("waits for confirmed restore before requesting a session", async () => {
    post.mockResolvedValueOnce({ targetGeneration: 4 }).mockResolvedValueOnce({ websocketPath: "/attach" });
    get.mockResolvedValueOnce({ status: "Suspended", conditions: { targetGeneration: 4, converged: false } })
      .mockResolvedValueOnce({ status: "Running", conditions: { targetGeneration: 4, converged: true } });
    const result = sandboxesApi.exec("sandbox", { command: ["true"] });
    await vi.advanceTimersByTimeAsync(100);
    expect(post).toHaveBeenCalledTimes(1);
    await vi.advanceTimersByTimeAsync(100);
    await expect(result).resolves.toEqual({ websocketPath: "/attach" });
    expect(post).toHaveBeenCalledTimes(2);
  });

  it("polls past an older degradation until the accepted wake converges", async () => {
    post.mockResolvedValueOnce({ targetGeneration: 4 }).mockResolvedValueOnce({ websocketPath: "/attach" });
    get.mockResolvedValueOnce({
      status: "Starting",
      conditions: { targetGeneration: 4, converged: false, degraded: { sinceGeneration: 3 } },
    }).mockResolvedValueOnce({
      status: "Running",
      conditions: { targetGeneration: 4, converged: true, degraded: { sinceGeneration: 3 } },
    });
    const result = expect(sandboxesApi.exec("sandbox", { command: ["true"] }))
      .resolves.toEqual({ websocketPath: "/attach" });
    await vi.advanceTimersByTimeAsync(100);
    expect(get).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledTimes(1);
    await vi.advanceTimersByTimeAsync(100);
    await result;
    expect(get).toHaveBeenCalledTimes(2);
    expect(post).toHaveBeenCalledTimes(2);
  });

  it("refuses a failure recorded for the accepted wake generation", async () => {
    post.mockResolvedValueOnce({ targetGeneration: 4 });
    get.mockResolvedValueOnce({
      status: "Error",
      conditions: { targetGeneration: 4, converged: false, degraded: { sinceGeneration: 4 } },
    });
    const result = expect(sandboxesApi.exec("sandbox", { command: ["true"] }))
      .rejects.toThrow("Sandbox restore failed");
    await vi.advanceTimersByTimeAsync(100);
    await result;
    expect(get).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledTimes(1);
  });

  it("does not start the command when a different generation supersedes wake", async () => {
    post.mockResolvedValueOnce({ targetGeneration: 4, mutationId: "wake" });
    get.mockResolvedValueOnce({
      status: "Running",
      conditions: { targetGeneration: 5, converged: true, degraded: { sinceGeneration: 3 } },
    }).mockResolvedValueOnce({ status: "succeeded" });
    const result = expect(sandboxesApi.exec("sandbox", { command: ["true"] })).rejects.toThrow("superseded");
    await vi.advanceTimersByTimeAsync(100);
    await result;
    expect(post).toHaveBeenCalledTimes(1);
  });

  it("reports a failed wake after the sandbox has settled as suspended again", async () => {
    post.mockResolvedValueOnce({ targetGeneration: 4, mutationId: "wake" });
    get.mockResolvedValueOnce({
      status: "Suspended",
      conditions: { targetGeneration: 5, observedGeneration: 5, converged: true },
    }).mockResolvedValueOnce({ status: "failed", error: "restore failed" });
    const result = expect(sandboxesApi.exec("sandbox", { command: ["true"] }))
      .rejects.toThrow("Sandbox restore failed");
    await vi.advanceTimersByTimeAsync(100);
    await result;
    expect(get).toHaveBeenLastCalledWith("/api/operations/wake");
    expect(post).toHaveBeenCalledTimes(1);
  });

  it("bounds a pending restore without claiming exec success", async () => {
    post.mockResolvedValueOnce({ targetGeneration: 4 });
    get.mockResolvedValue({ status: "Suspended", conditions: { targetGeneration: 4, converged: false } });
    const result = expect(sandboxesApi.exec("sandbox", { command: ["true"] })).rejects.toThrow("still pending");
    await vi.advanceTimersByTimeAsync(30_000);
    await result;
    expect(post).toHaveBeenCalledTimes(1);
  });
});

describe("snapshot file download", () => {
  afterEach(() => vi.restoreAllMocks());

  it("starts the browser download only once the server has agreed to it", async () => {
    const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {});
    vi.mocked(apiClient).mockRejectedValueOnce(new Error("not yet"));
    await expect(sandboxesApi.downloadSnapshotArtifact("sb", "s", "memory")).rejects.toThrow("not yet");
    expect(click).not.toHaveBeenCalled();

    vi.mocked(apiClient).mockResolvedValueOnce(undefined);
    await sandboxesApi.downloadSnapshotArtifact("sb", "s", "memory");
    expect(click).toHaveBeenCalledTimes(1);
    expect(click.mock.contexts[0]).toHaveProperty(
      "href",
      expect.stringMatching(/\/api\/sandboxes\/sb\/snapshots\/s\/artifacts\/memory$/)
    );
  });
});

it("keeps a preview request at its own endpoint", async () => {
  post.mockReset().mockResolvedValueOnce({});
  await sandboxesApi.openPreview("id/stop#", 3000, "/");
  expect(post).toHaveBeenCalledWith("/api/sandboxes/id%2Fstop%23/ports/3000/preview", { path: "/" });
});
