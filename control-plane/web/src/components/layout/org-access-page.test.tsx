import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { OrgAccessPage, PageActions } from "./org-access-page";

vi.mock("@/lib/hooks/use-current-org-access", () => ({
  useCurrentOrgAccess: () => ({
    orgId: "org",
    canManage: true,
    isLoading: false,
    error: null,
    retry: vi.fn(),
  }),
}));

afterEach(cleanup);

it("shows a section's actions beside the page title, not in the section", () => {
  render(
    <OrgAccessPage title="Groups" description="Manage groups.">
      {() => (
        <section data-testid="section">
          <PageActions>
            <button>Create Group</button>
          </PageActions>
        </section>
      )}
    </OrgAccessPage>
  );

  const button = screen.getByRole("button", { name: "Create Group" });
  const title = screen.getByRole("heading", { name: "Groups" });
  expect(screen.getByTestId("section")).not.toContainElement(button);
  expect(button.compareDocumentPosition(screen.getByTestId("section"))).toBe(
    Node.DOCUMENT_POSITION_FOLLOWING
  );
  expect(title.compareDocumentPosition(button)).toBe(
    Node.DOCUMENT_POSITION_FOLLOWING
  );
});
