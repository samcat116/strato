import { afterEach, expect, it, vi } from "vitest";
import { agentsApi } from "./agents";
import { api } from "./client";

afterEach(() => { vi.restoreAllMocks(); });

it("requests just the current page on initial load and refresh, preserving repeated filters", async () => {
  const get = vi.spyOn(api, "get").mockResolvedValue({ items: [], nextCursor: "more" });
  const signal = new AbortController().signal;
  for (const cursor of ["", "", "more"]) {
    await agentsApi.page("east", cursor, " edge ", ["label:r=a,b", "!annotation:private"], signal);
  }
  expect(get).toHaveBeenCalledTimes(3);
  expect(get.mock.calls.map(([path]) => {
    const url = new URL(path, "http://localhost");
    expect(url.pathname).toBe("/api/agents");
    expect(url.searchParams.getAll("filter")).toEqual(["label:r=a,b", "!annotation:private"]);
    expect(url.searchParams.get("organization_id")).toBe("east");
    expect(url.searchParams.get("limit")).toBe("25");
    expect(url.searchParams.get("q")).toBe("edge");
    return url.searchParams.get("cursor");
  })).toEqual(["", "", "more"]);
  expect(get.mock.calls.every((call) => call[2] === signal)).toBe(true);
});

it("loads only the overview for dashboard cards", async () => {
  const get = vi.spyOn(api, "get").mockResolvedValue({});
  await agentsApi.overview("west", ["a", "b"]);
  expect(get).toHaveBeenCalledTimes(1);
  expect(get).toHaveBeenCalledWith("/api/agents/reports/overview", { organization_id: "west", hosts: "a|b" }, undefined);
});

it("continues across empty pages only for complete-list consumers", async () => {
  const get = vi.spyOn(api, "get")
    .mockResolvedValueOnce({ items: [], nextCursor: "second" })
    .mockResolvedValueOnce({ items: [{ id: "last" }] });
  expect(await agentsApi.list("west")).toEqual([{ id: "last" }]);
  expect(get.mock.calls.map((call) => call[1]?.cursor)).toEqual(["", "second"]);
});
