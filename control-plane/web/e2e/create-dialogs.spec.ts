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
const images = [
  {
    id: "image-1",
    name: "ubuntu",
    status: "ready",
    architecture: "x86_64",
    compatibleHypervisors: ["qemu"],
    artifacts: [{ kind: "disk-image", status: "ready" }],
  },
  {
    id: "image-2",
    name: "microvm",
    status: "ready",
    architecture: "x86_64",
    compatibleHypervisors: ["firecracker"],
    defaultMemory: 2 * 1024 ** 3,
    defaultCmdline: "console=ttyS0 image=1",
    artifacts: [{ kind: "kernel", status: "ready" }, { kind: "rootfs", status: "ready" }],
  },
];
const GUARANTEED = "00000000-0000-0000-0000-000000000001";
const BURSTABLE = "00000000-0000-0000-0000-000000000002";
/** One site can run both kinds of workload as burstable, one only VMs, one neither. */
const sites = [
  { id: "00000000-0000-0000-0000-0000000000a1", name: "east", burstableBackends: ["qemuVM", "jailedFirecrackerSandbox"] },
  { id: "00000000-0000-0000-0000-0000000000a2", name: "west", burstableBackends: ["qemuVM"] },
  { id: "00000000-0000-0000-0000-0000000000a3", name: "lab", burstableBackends: [] },
].map((site) => ({
  ...site,
  status: "active",
  resourceClasses: [
    { kind: "guaranteed", siteID: site.id, classID: GUARANTEED, revision: 1, cpuAllocationRatio: 1, memoryAllocationRatio: 1, cpuWeight: 100, memoryHighPercent: 80 },
    { kind: "burstable", siteID: site.id, classID: BURSTABLE, revision: 2, cpuAllocationRatio: 4, memoryAllocationRatio: 1, cpuWeight: 100, memoryHighPercent: 80 },
  ],
}));
const spaces = [{ projectId: "e2e-project", siteId: sites[0].id, reservedGB: 100, status: "ready", endpoint: "https://s3.example.com" }];
const buckets = ["assets", "backups", "logs"].map((name) => ({
  id: `bucket-${name}`,
  name,
  projectId: "e2e-project",
  siteId: sites[0].id,
  endpoint: "https://s3.example.com",
  tenant: "strato-tenant",
  status: "ready",
  versioning: false,
  objectLock: false,
  publicRead: false,
}));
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
    if (url.pathname === "/api/vm-cpu-types") {
      await route.fulfill({
        json: { default: "x86-64-v3", types: ["host", "x86-64-v2", "x86-64-v3", "x86-64-v4", "EPYC-Milan", "EPYC-Rome"] },
      });
      return;
    }
    let items: unknown[] = [];
    if (url.pathname === "/api/organizations") items = [organization];
    else if (url.pathname.endsWith("/projects")) {
      items = [{ id: "e2e-project", name: "platform", organizationId: "e2e-org", environments: ["development", "production"], defaultEnvironment: "development" }];
    } else if (url.pathname === "/api/sites") items = sites;
    else if (url.pathname.endsWith("/object-storage")) items = spaces;
    else if (url.pathname === "/api/buckets") items = buckets;
    else if (url.pathname.endsWith("/networks")) items = networks;
    else if (url.pathname.endsWith("/images")) items = images;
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
    { path: "/storage/buckets", button: "Create Bucket" },
    { path: "/storage/buckets", button: "Create Access Key" },
    { path: "/storage/buckets", button: "Reserve Space" },
    { path: "/sites", button: "Create Site" },
    { path: "/projects", button: "Create Project" },
    { path: "/settings/api-keys", button: "Create API Key", submit: "Create Key" },
    { path: "/settings/organization", button: "Create Stream", tab: "SSF" },
    { path: "/settings/webhooks", button: "Create Webhook" },
  ]) {
    test(`${button} shows the whole form at once`, async ({ page }) => {
      await fixture(page);
      const dialog = await openDialog(page, path, button, tab);
      await expect(dialog.getByRole("button", { name: submit, exact: true })).toBeInViewport({ ratio: 1 });
      expect(await scrolledParts(dialog)).toEqual([]);
    });
  }

  for (const { path, button, tab: pageTab } of [
    { path: "/vms", button: "Create VM" },
    { path: "/images", button: "Add Image" },
    { path: "/settings/organization", button: "Create Provider", tab: "OIDC" },
  ]) {
    test(`every ${button} tab shows its whole form at once`, async ({ page }) => {
      await fixture(page);
      const dialog = await openDialog(page, path, button, pageTab);
      for (const tab of await dialog.getByRole("tab").all()) {
        await tab.click();
        await expect(tab).toHaveAttribute("aria-selected", "true");
        await expect(dialog.locator("button[type=submit]")).toBeInViewport({ ratio: 1 });
        expect(await scrolledParts(dialog), (await tab.textContent()) ?? "").toEqual([]);
      }
    });
  }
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

test("a VM's maximum size can't be below the size it starts with", async ({ page }) => {
  const { writes } = await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByLabel("Name", { exact: true }).fill("web-1");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-1");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("tab", { name: "Compute & Storage" }).click();
  await dialog.getByLabel("Maximum CPU (optional)", { exact: true }).fill("8");
  await dialog.getByLabel("Maximum memory (GiB, optional)", { exact: true }).fill("2");
  await dialog.getByRole("button", { name: "Create VM" }).click();

  await expect(page.getByText("Maximum memory must be a whole number from 4 to 65536")).toBeVisible();
  await expect(dialog.getByLabel("Maximum memory (GiB, optional)", { exact: true })).toBeFocused();
  expect(writes).toEqual([]);

  await dialog.getByLabel("Maximum memory (GiB, optional)", { exact: true }).fill("16");
  const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/vms"));
  await dialog.getByRole("button", { name: "Create VM" }).click();
  expect((await request).postDataJSON()).toMatchObject({ cpu: 2, maxCpu: 8, memory: 4 * 1024 ** 3, maxMemory: 16 * 1024 ** 3 });
});

test("a VM is created in the chosen environment", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await expect(dialog.getByLabel("Environment", { exact: true })).toHaveValue("development");
  await dialog.getByLabel("Environment", { exact: true }).selectOption("production");
  await dialog.getByLabel("Name", { exact: true }).fill("web-1");
  await dialog.getByLabel("Hostname (optional)", { exact: true }).fill("web-prod");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-1");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("tab", { name: "Compute & Storage" }).click();
  await expect(dialog.getByLabel("Kernel command line (optional)", { exact: true })).toHaveCount(0);
  const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/vms"));
  await dialog.getByRole("button", { name: "Create VM" }).click();
  const body = (await request).postDataJSON();
  expect(body).toMatchObject({ environment: "production", hostname: "web-prod" });
  expect(body).not.toHaveProperty("cmdline");
});

test("a VM names a CPU type only when one is chosen", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByLabel("Name", { exact: true }).fill("web-1");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-1");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("tab", { name: "Compute & Storage" }).click();
  const cpuType = dialog.getByLabel("CPU type", { exact: true });
  await expect(cpuType.getByRole("option", { name: "Default (x86-64-v3)" })).toBeAttached();

  const create = async () => {
    const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/vms"));
    await dialog.getByRole("button", { name: "Create VM" }).click();
    return (await request).postDataJSON();
  };
  expect(await create()).not.toHaveProperty("cpuType");
  await cpuType.selectOption("EPYC-Milan");
  expect(await create()).toMatchObject({ cpuType: "EPYC-Milan" });
});

test("a VM is created with the identity daemon only when asked", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByLabel("Name", { exact: true }).fill("web-1");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-1");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("tab", { name: "Guest Setup" }).click();
  const daemon = dialog.getByLabel(/^Install Strato identity daemon/);
  await expect(daemon).not.toBeChecked();
  await daemon.click();
  await expect(daemon).toBeChecked();
  const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/vms"));
  await dialog.getByRole("button", { name: "Create VM" }).click();
  expect((await request).postDataJSON()).toMatchObject({ guestIdentityEnabled: true });
});

test("a Firecracker VM can replace its image's kernel command line", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByLabel("Name", { exact: true }).fill("micro-1");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-2");
  await expect(dialog.getByLabel("Memory (GiB)", { exact: true })).toHaveValue("2");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("tab", { name: "Compute & Storage" }).click();
  const cmdline = dialog.getByLabel("Kernel command line (optional)", { exact: true });
  await expect(cmdline).toHaveAttribute("placeholder", "console=ttyS0 image=1");
  await cmdline.fill("console=ttyS0 quiet");
  const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/vms"));
  await dialog.getByRole("button", { name: "Create VM" }).click();
  expect((await request).postDataJSON()).toMatchObject({ cmdline: "console=ttyS0 quiet", memory: 2 * 1024 ** 3 });
});

test("a VM is created as burstable at a site that can enforce it", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByLabel("Name", { exact: true }).fill("dev-1");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-1");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("tab", { name: "Compute & Storage" }).click();
  const resourceClass = dialog.getByLabel("Resource class", { exact: true });
  await expect(resourceClass).toHaveText("Guaranteed · any site");
  await resourceClass.click();
  await expect(page.getByRole("option", { name: "Burstable · lab (unavailable)" })).toBeDisabled();
  await page.getByRole("option", { name: "Burstable · west" }).click();
  await dialog.getByRole("button", { name: "About Resource class" }).hover();
  await expect(page.getByRole("tooltip")).toContainText("shares each host CPU between up to 4 vCPUs");
  const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/vms"));
  await dialog.getByRole("button", { name: "Create VM" }).click();
  expect((await request).postDataJSON()).toMatchObject({
    resourceClass: { siteID: "00000000-0000-0000-0000-0000000000a2", classID: BURSTABLE },
  });
});

test("a Firecracker VM can't be burstable", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-1");
  await dialog.getByRole("tab", { name: "Compute & Storage" }).click();
  await dialog.getByLabel("Resource class", { exact: true }).click();
  await page.getByRole("option", { name: "Burstable · east" }).click();
  await dialog.getByRole("tab", { name: "General" }).click();
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-2");
  await dialog.getByRole("tab", { name: "Compute & Storage" }).click();
  await expect(dialog.getByText("Burstable needs a QEMU VM")).toBeVisible();
  await dialog.getByLabel("Resource class", { exact: true }).click();
  await expect(page.getByRole("option", { name: "Burstable · east (unavailable)" })).toBeDisabled();
  await expect(page.getByRole("option", { name: "Guaranteed · east" })).toBeEnabled();
});

test("a sandbox is burstable only where hosts can jail it", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/sandboxes", "Create Sandbox");
  await dialog.getByLabel("Name", { exact: true }).fill("job-1");
  await dialog.getByLabel("Environment", { exact: true }).selectOption("production");
  await dialog.getByLabel("Start after creation", { exact: true }).check();
  await dialog.getByLabel("Resource class", { exact: true }).click();
  await expect(page.getByRole("option", { name: "Burstable · west (unavailable)" })).toBeDisabled();
  await page.getByRole("option", { name: "Burstable · east" }).click();
  await dialog.getByLabel(/^(OCI )?Image/).first().fill("alpine:3");
  const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/sandboxes"));
  await dialog.getByRole("button", { name: "Create Sandbox" }).click();
  expect((await request).postDataJSON()).toMatchObject({
    environment: "production",
    start: true,
    resourceClass: { siteID: "00000000-0000-0000-0000-0000000000a1", classID: BURSTABLE },
  });
});

test("a volume is created with its environment and I/O limits", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/storage/volumes", "Create Volume");
  await dialog.getByLabel("Name", { exact: true }).fill("data");
  await expect(dialog.getByLabel("Environment", { exact: true })).toHaveValue("development");
  await dialog.getByLabel("Environment", { exact: true }).selectOption("production");
  await dialog.getByLabel("Operations per second", { exact: true }).fill("500");
  await dialog.getByLabel("Throughput (MiB/s)", { exact: true }).fill("2");
  const request = page.waitForRequest((candidate) => candidate.method() === "POST" && candidate.url().endsWith("/api/volumes"));
  await dialog.getByRole("button", { name: "Create Volume" }).click();
  expect((await request).postDataJSON()).toMatchObject({ environment: "production", iopsTotal: 500, bpsTotal: 2 * 1024 ** 2 });
});

test("Create VM locks its fields while the request is in flight", async ({ page }) => {
  await fixture(page);
  let release = () => {};
  const held = new Promise<void>((resolve) => (release = resolve));
  let body: Record<string, unknown> = {};
  await page.route("**/api/vms", async (route) => {
    if (route.request().method() !== "POST") return route.fallback();
    body = route.request().postDataJSON();
    await held;
    await route.fulfill({ status: 403, json: { reason: "Not today" } });
  });
  const dialog = await openDialog(page, "/vms", "Create VM");
  const name = dialog.getByLabel("Name", { exact: true });
  await name.fill("web-1");
  await dialog.getByLabel("Image", { exact: true }).selectOption("image-1");
  await dialog.getByLabel("Network", { exact: true }).selectOption("net-1");
  await dialog.getByRole("button", { name: "Create VM" }).click();

  await expect(name).toBeDisabled();
  release();
  await expect(name).toBeEnabled();
  await expect(name).toHaveValue("web-1");
  expect(body).toMatchObject({
    name: "web-1",
    imageId: "image-1",
    cpu: 2,
    memory: 4 * 1024 ** 3,
    disk: 50 * 1024 ** 3,
    networkInterfaces: [{ networkId: "net-1" }],
  });
});

test("a short window scrolls the fields and keeps the buttons in view", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 600 });
  await fixture(page);
  const dialog = await openDialog(page, "/networks", "Create Network");
  await expect(dialog.getByRole("heading", { name: "Create Network" })).toBeInViewport({ ratio: 1 });
  await expect(dialog.getByRole("button", { name: "Create Network" })).toBeInViewport({ ratio: 1 });
  expect(await scrolledParts(dialog)).toHaveLength(1);
});

test("password managers leave a VM's name alone but may fill its SSH key", async ({ page }) => {
  await fixture(page);
  const dialog = await openDialog(page, "/vms", "Create VM");
  await expect(dialog.getByLabel("Name", { exact: true })).toHaveAttribute("data-1p-ignore");
  await expect(dialog.getByLabel("Name", { exact: true })).toHaveAttribute("autocomplete", "off");
  await expect(dialog.getByRole("textbox", { name: "SSH Public Key (optional)" })).not.toHaveAttribute("data-1p-ignore");
});

test("the label filter is on the search box's line", async ({ page }) => {
  await fixture(page);
  await page.goto("/vms");
  const search = (await page.getByPlaceholder(/^Search virtual machines/).boundingBox())!;
  const filter = (await page.getByRole("button", { name: "Filter by Label" }).boundingBox())!;
  expect(filter.y).toBe(search.y);
  expect(filter.x).toBeGreaterThan(search.x + search.width - 1);
});
