import { expect, test } from "@playwright/test";

test("add and remove a GitHub Actions trust from a service account", async ({ page }, testInfo) => {
  const origin = `http://127.0.0.1:${process.env.E2E_APP_PORT ?? 3100}`;
  await page.context().addCookies([
    { name: "strato-e2e", value: "terminal", url: origin },
    { name: "strato-e2e-project", value: "yes", url: origin },
  ]);
  const accountID = "00000000-0000-0000-0000-000000000123";
  const trusts: Record<string, unknown>[] = [];
  await page.route("**/api/**", async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.pathname === "/api/authorization/check") {
      const checks = request.postDataJSON().checks as { key: string }[];
      await route.fulfill({ json: { results: Object.fromEntries(checks.map((check) => [check.key, true])) } });
      return;
    }
    if (url.pathname === "/api/organizations/e2e-org") {
      await route.fulfill({ json: { id: "e2e-org", name: "Terminal tests", userRole: "admin" } });
      return;
    }
    if (url.pathname === "/api/projects/e2e-project/service-accounts") {
      await route.fulfill({ json: [{ id: accountID, name: "deploy-bot", projectId: "e2e-project", projectRoles: [] }] });
      return;
    }
    if (url.pathname === `/api/service-accounts/${accountID}/registrations`) {
      await route.fulfill({ json: [] });
      return;
    }
    if (url.pathname === `/api/service-accounts/${accountID}/oidc-trusts`) {
      if (request.method() === "POST") {
        const body = request.postDataJSON() as Record<string, unknown>;
        expect(body.subject).toBe("repo:owner@123/repo@456:ref:refs/heads/main");
        expect(body.claims).toEqual({ repository_id: "456", repository_owner_id: "123" });
        const trust = { ...body, id: "trust-1", serviceAccountId: accountID, audience: "https://strato.example.com", createdBy: "user:test" };
        trusts.push(trust);
        await route.fulfill({ status: 201, json: trust });
      } else {
        await route.fulfill({ json: trusts });
      }
      return;
    }
    if (url.pathname === `/api/service-accounts/${accountID}/oidc-trusts/trust-1` && request.method() === "DELETE") {
      trusts.length = 0;
      await route.fulfill({ status: 204 });
      return;
    }
    await route.fulfill({ json: [] });
  });

  await page.goto("/settings/project-integrations");
  await page.getByRole("button", { name: "Identities of deploy-bot" }).click();
  const dialog = page.getByRole("dialog", { name: "Identities of deploy-bot" });
  await expect(dialog.getByText("SPIFFE IDs", { exact: true })).toBeVisible();
  await dialog.getByLabel("Trust name").fill("release-main");
  await dialog.getByLabel("Repository", { exact: true }).fill("owner/repo");
  await dialog.getByRole("textbox", { name: "Numeric owner ID" }).fill("123");
  await dialog.getByRole("textbox", { name: "Numeric repository ID" }).fill("456");
  await expect(dialog.getByText("repo:owner@123/repo@456:ref:refs/heads/main")).toBeVisible();
  await dialog.getByText("Exact subject").scrollIntoViewIfNeeded();
  await page.waitForTimeout(300);
  await dialog.screenshot({ path: testInfo.outputPath("oidc-trust-form.png") });
  await dialog.getByRole("button", { name: "Add trust" }).click();
  await expect(dialog.getByText("Workflow for release-main")).toBeVisible();
  await expect(dialog.getByText(`--service-account ${accountID}`, { exact: false })).toBeVisible();
  await expect(page.getByText("OIDC trust added")).toBeVisible();
  await expect(page.getByText("OIDC trust added")).toBeHidden();
  await dialog.getByText("Workflow for release-main").scrollIntoViewIfNeeded();
  await page.waitForTimeout(300);
  await dialog.screenshot({ path: testInfo.outputPath("oidc-trust-workflow.png") });
  await dialog.evaluate((element) => { element.scrollTop = 0; });
  await page.waitForTimeout(300);
  await dialog.screenshot({ path: testInfo.outputPath("oidc-trust-management.png") });

  await dialog.getByRole("button", { name: "Remove OIDC trust release-main" }).click();
  const confirmation = page.getByRole("dialog", { name: "Remove OIDC trust" });
  await expect(confirmation.getByText(/tokens issued through this trust stop working immediately/)).toBeVisible();
  await confirmation.getByRole("button", { name: "Remove" }).click();
  await expect(dialog.getByText("No outside issuers trusted yet.")).toBeVisible();
});
