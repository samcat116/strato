import { expect, test, type Locator, type Page } from "@playwright/test";

const securityGroups = ["default", "web", "database", "ssh"].map((name, index) => ({
  id: `sg-${index}`,
  name,
  description: `${name} rules`,
  rules: [],
}));
const networks = [
  {
    id: "net-1",
    name: "app-net",
    subnet: "10.1.0.0/24",
    projectId: "e2e-project",
    attachedInterfaceCount: 0,
    dhcpEnabled: true,
    resolverEnabled: true,
    metadataEnabled: true,
    dnsServers: [],
    conditions: { generation: 1, observedGeneration: 1, converged: true },
  },
];
const organization = { id: "e2e-org", name: "Dialog tests", description: "", userRole: "admin" };

async function fixture(page: Page) {
  const url = `http://127.0.0.1:${process.env.E2E_APP_PORT ?? 3100}`;
  await page.context().addCookies([
    { name: "strato-e2e", value: "terminal", url },
    { name: "strato-e2e-project", value: "yes", url },
  ]);
  const writes: string[] = [];
  await page.route("**/api/**", async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.pathname === "/api/authorization/check") {
      const checks = request.postDataJSON().checks as { key: string }[];
      await route.fulfill({ json: { results: Object.fromEntries(checks.map((check) => [check.key, true])) } });
      return;
    }
    if (request.method() !== "GET") {
      writes.push(`${request.method()} ${url.pathname}`);
      await route.fulfill({ status: 403, json: { reason: "The fixture accepts no writes" } });
      return;
    }
    if (url.pathname === "/api/organizations/e2e-org") {
      await route.fulfill({ json: organization });
      return;
    }
    let items: unknown[] = [];
    if (url.pathname === "/api/organizations") items = [organization];
    else if (url.pathname.endsWith("/projects")) {
      items = [{ id: "e2e-project", name: "platform", organizationId: "e2e-org", environments: ["development"], defaultEnvironment: "development" }];
    } else if (url.pathname.endsWith("/networks")) items = networks;
    else if (url.pathname.endsWith("/security-groups")) items = securityGroups;
    const paged = url.searchParams.has("limit") || url.searchParams.has("cursor");
    await route.fulfill({ json: paged ? { items, total: items.length, limit: 500, offset: 0 } : items });
  });
  return { writes };
}

async function openDialog(page: Page, path: string, button: string, tab?: string) {
  await page.goto(path);
  if (tab) await page.getByRole("tab", { name: tab, exact: true }).click();
  await page.getByRole("button", { name: button, exact: true }).first().click();
  const dialog = page.getByRole("dialog");
  await expect(dialog).toBeVisible();
  return dialog;
}

/** Elements inside the dialog that can't show all of their content at once. */
async function scrolledParts(dialog: Locator) {
  return dialog.evaluate((root) =>
    [root, ...root.querySelectorAll("*")]
      .filter((element) => /auto|scroll/.test(getComputedStyle(element).overflowY))
      .filter((element) => element.scrollHeight > element.clientHeight + 1)
      .map((element) => `${element.tagName} ${element.clientHeight} < ${element.scrollHeight}`)
  );
}

test.describe("in a 1280×720 window", () => {
  test.use({ viewport: { width: 1280, height: 720 } });

  for (const { path, button, submit = button, tab } of [
    { path: "/sandboxes", button: "Create Sandbox" },
    { path: "/networks", button: "Create Network" },
    { path: "/storage/volumes", button: "Create Volume" },
    { path: "/sites", button: "Create Site" },
    { path: "/projects", button: "Create Project" },
    { path: "/settings/api-keys", button: "Create API Key", submit: "Create Key" },
    { path: "/settings/organization", button: "Add Provider", tab: "OIDC" },
    { path: "/settings/organization", button: "Add Stream", tab: "SSF" },
    { path: "/settings/webhooks", button: "Create Webhook" },
  ]) {
    test(`${button} shows the whole form at once`, async ({ page }) => {
      await fixture(page);
      const dialog = await openDialog(page, path, button, tab);
      await expect(dialog.getByRole("button", { name: submit })).toBeInViewport({ ratio: 1 });
      expect(await scrolledParts(dialog)).toEqual([]);
    });
  }

  test("every Create VM tab shows its whole form at once", async ({ page }) => {
    await fixture(page);
    const dialog = await openDialog(page, "/vms", "Create VM");
    for (const tab of await dialog.getByRole("tab").all()) {
      await tab.click();
      await expect(tab).toHaveAttribute("aria-selected", "true");
      await expect(dialog.getByRole("button", { name: "Create VM" })).toBeInViewport({ ratio: 1 });
      expect(await scrolledParts(dialog), (await tab.textContent()) ?? "").toEqual([]);
    }
  });
});

test("a rejected VM returns to the tab and field that need attention", async ({ page }) => {
  const { writes } = await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByRole("tab", { name: "Guest Setup" }).click();
  await dialog.getByRole("button", { name: "Create VM" }).click();

  await expect(dialog.getByRole("tab", { name: "General" })).toHaveAttribute("aria-selected", "true");
  await expect(dialog.getByLabel("Name", { exact: true })).toBeFocused();
  await expect(page.getByText("Please enter a VM name")).toBeVisible();
  expect(writes).toEqual([]);
});

test("the network chosen on General is the VM's first interface", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("tab", { name: "Networking" }).click();
  await expect(dialog.getByRole("combobox").first()).toHaveValue("net-1");
});

test("a short window scrolls the fields and keeps the buttons in view", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 600 });
  await fixture(page);
  const dialog = await openDialog(page, "/networks", "Create Network");
  await expect(dialog.getByRole("heading", { name: "Create Network" })).toBeInViewport({ ratio: 1 });
  await expect(dialog.getByRole("button", { name: "Create Network" })).toBeInViewport({ ratio: 1 });
  expect(await scrolledParts(dialog)).toHaveLength(1);
});
