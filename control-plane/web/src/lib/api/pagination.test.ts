import { beforeEach, describe, expect, it, vi } from "vitest";
import { api } from "./client";
import { listAllCursorPages, listAllPages, MAX_CURSOR_REQUESTS } from "./pagination";

vi.mock("./client", () => ({
  api: { get: vi.fn() },
}));

const get = vi.mocked(api.get);

describe("listAllPages", () => {
  beforeEach(() => get.mockReset());

  it("drains every server page without dropping rows beyond the first 500", async () => {
    get
      .mockResolvedValueOnce({ items: [1, 2], total: 3, limit: 2, offset: 0 })
      .mockResolvedValueOnce({ items: [3], total: 3, limit: 2, offset: 2 });

    await expect(listAllPages<number>("/api/things", { project_id: "p1" }))
      .resolves.toEqual([1, 2, 3]);
    expect(get).toHaveBeenNthCalledWith(1, "/api/things", {
      project_id: "p1",
      limit: "500",
      offset: "0",
    }, undefined);
    expect(get).toHaveBeenNthCalledWith(2, "/api/things", {
      project_id: "p1",
      limit: "500",
      offset: "2",
    }, undefined);
  });

  it("fails instead of looping forever when pagination stops making progress", async () => {
    get.mockResolvedValue({ items: [], total: 2, limit: 500, offset: 0 });

    await expect(listAllPages("/api/things")).rejects.toThrow(
      "Pagination stalled"
    );
    expect(get).toHaveBeenCalledTimes(1);
  });

  it("passes cancellation through every page request", async () => {
    const controller = new AbortController();
    get.mockResolvedValueOnce({ items: [1], total: 1, limit: 500, offset: 0 });

    await listAllPages<number>("/api/things", {}, controller.signal);

    expect(get).toHaveBeenCalledWith(
      "/api/things",
      { limit: "500", offset: "0" },
      controller.signal
    );
  });
});

describe("listAllCursorPages", () => {
  beforeEach(() => get.mockReset());

  it("follows nextCursor through short and empty pages until it is absent", async () => {
    get
      .mockResolvedValueOnce({ items: [1, 2], limit: 500, nextCursor: "c1" })
      .mockResolvedValueOnce({ items: [], limit: 500, nextCursor: "c2" })
      .mockResolvedValueOnce({ items: [3], limit: 500 });

    await expect(listAllCursorPages<number>("/api/vms", { organization_id: "o1" }))
      .resolves.toEqual([1, 2, 3]);
    expect(get).toHaveBeenCalledTimes(3);
    expect(get).toHaveBeenNthCalledWith(1, "/api/vms", {
      organization_id: "o1",
      limit: "500",
      cursor: "",
    }, undefined);
    expect(get).toHaveBeenNthCalledWith(2, "/api/vms", {
      organization_id: "o1",
      limit: "500",
      cursor: "c1",
    }, undefined);
    expect(get).toHaveBeenNthCalledWith(3, "/api/vms", {
      organization_id: "o1",
      limit: "500",
      cursor: "c2",
    }, undefined);
  });

  it("fails when the cursor does not advance", async () => {
    get.mockResolvedValue({ items: [], limit: 500, nextCursor: "same" });

    await expect(listAllCursorPages("/api/vms")).rejects.toThrow("did not advance");
    expect(get).toHaveBeenCalledTimes(2);
  });

  it("stops after a bounded number of requests", async () => {
    let n = 0;
    get.mockImplementation(async () => ({ items: [], limit: 500, nextCursor: `c${++n}` }));

    await expect(listAllCursorPages("/api/vms")).rejects.toThrow("did not finish");
    expect(get).toHaveBeenCalledTimes(MAX_CURSOR_REQUESTS);
  });
});
