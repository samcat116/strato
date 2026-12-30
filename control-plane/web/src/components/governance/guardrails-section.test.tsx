import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, cleanup, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ApiError } from "@/lib/api/client";
import { GuardrailsSection } from "./guardrails-section";

const state = vi.hoisted(() => ({ isSystemAdmin: false, allowed: [] as string[] }));
const api = vi.hoisted(() => ({ effectiveGuardrails: vi.fn(), attachedGuardrails: vi.fn() }));

vi.mock("@/lib/api/platform-services", () => ({ platformOperationsApi: api }));
vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { isSystemAdmin: state.isSystemAdmin } }),
}));
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: (checks: { key: string }[]) => ({
    permissions: Object.fromEntries(checks.map(({ key }) => [key, state.allowed.includes(key)])),
  }),
}));

const places = [
  { type: "project", id: "project" },
  { type: "organizational_unit", id: "folder" },
  { type: "organization", id: "org" },
];
const guardrail = (name: string, place: number, enabled = true) => ({
  id: name,
  name,
  node: places[place],
  effect: "forbid",
  actions: ["vm:delete"],
  principalMatch: { kind: "any" },
  resourceMatch: { kind: "any" },
  shape: "unconditional",
  authored: false,
  enabled,
});

function renderSection() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const view = render(
    <QueryClientProvider client={client}>
      <GuardrailsSection projectId="project" projectName="Edge" />
    </QueryClientProvider>
  );
  return { ...view, client };
}

const editable = () =>
  screen.queryAllByRole("button", { name: /^Edit/ }).map((button) => button.getAttribute("aria-label"));

beforeEach(() => {
  Object.assign(state, { isSystemAdmin: false, allowed: [] });
  api.effectiveGuardrails.mockResolvedValue({
    ancestors: places,
    guardrails: [guardrail("on-org", 2), guardrail("on-project", 0)],
  });
  api.attachedGuardrails.mockResolvedValue({ guardrails: [] });
});
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

describe("guardrails of a project", () => {
  it("still shows them to someone who may not read the places above", async () => {
    api.attachedGuardrails.mockImplementation(async (_: string, id: string) => {
      if (id !== "project") throw new ApiError(403, "Forbidden");
      return { guardrails: [guardrail("switched-off", 0, false)] };
    });
    renderSection();
    expect(await screen.findByText("on-org")).toBeVisible();
    expect(screen.getByText("switched-off")).toBeVisible();
    expect(editable()).toEqual([]);
  });

  it("can be changed by whoever may change policies there or above", async () => {
    state.allowed = ["folder"];
    renderSection();
    await screen.findByText("on-org");
    expect(editable()).toEqual(["Edit on-project"]);
  });

  it("can always be changed by a system administrator", async () => {
    state.isSystemAdmin = true;
    renderSection();
    await screen.findByText("on-org");
    expect(editable()).toHaveLength(2);
  });

  it("say nothing to someone who may not read them, but do show a failure", async () => {
    api.effectiveGuardrails.mockRejectedValueOnce(new ApiError(403, "Forbidden"));
    const { container, client } = renderSection();
    await waitFor(() =>
      expect(client.getQueryCache().getAll().map(({ state }) => state.status)).toContain("error")
    );
    // The query tells its component in a later task.
    await act(() => new Promise((resolve) => setTimeout(resolve, 10)));
    expect(container).toBeEmptyDOMElement();
    cleanup();

    api.effectiveGuardrails.mockRejectedValueOnce(new ApiError(500, "Broken"));
    renderSection();
    expect(await screen.findByText("Guardrails")).toBeVisible();
  });
});
