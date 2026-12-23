import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { HierarchyIntegritySection } from "./hierarchy-integrity-section";

const { repair, issues } = vi.hoisted(() => {
  const issue = (id: string, entityName: string, type: string) => ({
    id,
    entityId: id,
    entityName,
    entityType: "ou",
    type,
    severity: "warning",
    description: `${entityName} is off.`,
    autoRepairable: type === "broken_path",
  });
  return {
    repair: vi.fn(),
    issues: [
      issue("i-1", "Research", "broken_path"),
      issue("i-2", "Billing", "broken_path"),
      issue("i-3", "Legacy", "circular_reference"),
    ],
  };
});

vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
vi.mock("@/providers/confirmation-provider", () => ({
  confirmAction: () => Promise.resolve(true),
}));
vi.mock("@/lib/hooks/use-governance", () => ({
  useHierarchyValidation: () => ({ data: { issues }, isLoading: false }),
  useRepairHierarchyIssues: () => ({ mutateAsync: repair, isPending: false }),
}));

const checkbox = (name: string) =>
  screen.getByLabelText<HTMLInputElement>(`Select ${name}`);

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("HierarchyIntegritySection", () => {
  it("repairs only the selected issue and reports what remains", async () => {
    repair.mockResolvedValue({
      success: false,
      summary: "Repaired 1 of 3 issues; 2 remain.",
      repairedIssues: [
        {
          issueId: "i-1",
          issueType: "broken_path",
          action: "rebuilt_path",
          details: "Folder 'Research' path rebuilt",
        },
      ],
      remainingIssues: issues.slice(1),
    });
    render(<HierarchyIntegritySection />);
    fireEvent.click(checkbox("Research"));
    fireEvent.click(screen.getByRole("button", { name: "Repair Selected (1)" }));

    await waitFor(() => expect(repair).toHaveBeenCalledWith(["i-1"]));
    const report = await screen.findByRole("status");
    expect(report.textContent).toContain("Repaired 1 of 3 issues; 2 remain.");
    expect(report.textContent).toContain("Folder 'Research' path rebuilt");
    expect(report.textContent).toContain(
      "Billing (drifted path), Legacy (circular reference)"
    );
  });

  it("lists an issue it can't repair without letting it be selected", () => {
    render(<HierarchyIntegritySection />);
    expect(checkbox("Legacy").disabled).toBe(true);
    fireEvent.click(
      screen.getByRole("button", { name: "Select All Repairable" })
    );
    expect(checkbox("Research").checked).toBe(true);
    expect(checkbox("Billing").checked).toBe(true);
    expect(checkbox("Legacy").checked).toBe(false);
    expect(
      screen.getByRole("button", { name: "Repair Selected (2)" })
    ).toBeTruthy();
  });
});
