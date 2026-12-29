import { expect, test, type Locator, type Page } from "@playwright/test";

const billing = { type: "project", id: "11111111-1111-4111-8111-111111111111", name: "billing" };
const bob = { type: "user", id: "22222222-2222-4222-8222-222222222222", name: "bob" };
const catalog = [
  {
    service: "vm",
    actions: [
      { action: "vm:read", service: "vm", roles: ["viewer", "operator", "editor", "admin"] },
      { action: "vm:restart", service: "vm", roles: ["operator", "editor", "admin"] },
    ],
  },
];

async function fixture(page: Page) {
  const url = `http://127.0.0.1:${process.env.E2E_APP_PORT ?? 3100}`;
  await page.context().addCookies([{ name: "strato-e2e", value: "terminal", url }]);
  const created: Record<string, unknown>[] = [];
  await page.route("**/api/**", async (route) => {
    const request = route.request();
    const { pathname, searchParams } = new URL(request.url());
    if (pathname === "/api/authorization/check") {
      const checks = request.postDataJSON().checks as { key: string }[];
      await route.fulfill({ json: { results: Object.fromEntries(checks.map(({ key }) => [key, true])) } });
    } else if (pathname === "/api/policies/lookup") {
      await route.fulfill({ json: { who: [bob], where: [billing] } });
    } else if (pathname === "/api/policies/preview") {
      await route.fulfill({
        json: { actions: ["vm:read"], people: 1, machines: 0, affected: [], hiddenAffected: 0 },
      });
    } else if (pathname === "/api/policies" && request.method() === "POST") {
      const body = request.postDataJSON();
      created.push(body);
      await route.fulfill({
        status: 201,
        json: {
          ...body, id: "33333333-3333-4333-8333-333333333333", organizationId: "e2e-org", origin: "manual",
          who: [bob], where: [billing], hiddenPlaces: 0, canChange: true, canDetach: false, ended: false, revision: 1,
        },
      });
    } else if (pathname === "/api/iam/actions") {
      await route.fulfill({ json: { services: catalog } });
    } else if (pathname.endsWith("/hierarchy")) {
      // Names from places the viewer can't list are looked up instead.
      await route.fulfill({ status: 403, json: { reason: "Not for this fixture" } });
    } else {
      const items = pathname === "/api/organizations" ? [{ id: "e2e-org", name: "Policy tests" }] : [];
      await route.fulfill({
        json: searchParams.has("limit") ? { items, total: items.length, limit: 100, offset: 0 } : items,
      });
    }
  });
  return { created };
}

/** Types a file once the page answers to typing. */
async function writeFile(page: Page, text: string, answer: Locator) {
  await expect(async () => {
    await page.getByLabel("Policy file").fill("");
    await page.getByLabel("Policy file").fill(text);
    await expect(answer).toBeVisible({ timeout: 2000 });
  }).toPass();
}

test("a policy written as a file fills the form, and a form edit changes the file", async ({ page }) => {
  const state = await fixture(page);
  await page.goto("/access/policies/new");
  const file = page.getByLabel("Policy file");
  await writeFile(
    page,
    "name: bob-views\nallow: [vm:viewer]\nwho:\n  - user: bob@example.com\nwhere:\n  - project: billing\nuntil: 2027-01-31\n",
    page.getByRole("button", { name: "Remove bob" })
  );
  await expect(page.getByLabel("Name", { exact: true })).toHaveValue("bob-views");
  await expect(page.getByText(/Gives 1 person 1 permission in 1 place/)).toBeVisible();

  await page.getByRole("combobox", { name: "Add a permission" }).fill("vm:restart");
  await page.keyboard.press("Enter");
  await expect(file).toHaveValue(/- vm:viewer\n {2}- vm:restart\n/);

  await page.getByRole("button", { name: "Create Policy" }).click();
  await expect(page).toHaveURL(/\/access\/policies$/);
  expect(state.created).toEqual([
    expect.objectContaining({
      name: "bob-views", effect: "allow", permissions: ["vm:viewer", "vm:restart"],
      who: [{ type: "user", id: bob.id }], where: [{ type: "project", id: billing.id }],
      until: "2027-02-01T00:00:00Z",
    }),
  ]);
});

test("a mistake in the file is named and keeps the policy from being saved", async ({ page }) => {
  await fixture(page);
  await page.goto("/access/policies/new");
  await writeFile(page, "name: typo\nalow: [viewer]\n", page.getByText(/"alow" isn't a field/));
  await expect(page.getByRole("button", { name: "Create Policy" })).toBeDisabled();
});
