import { expect, test, type Page } from "@playwright/test";

test("preserves a protected deep link when redirecting to login", async ({ page }) => {
  await page.goto("/vms/vm-1?tab=logs#tail");

  await expect(page).toHaveURL(
    /\/login\?next=%2Fvms%2Fvm-1%3Ftab%3Dlogs%23tail$/
  );
  await expect(page.getByRole("heading", { name: "Sign in to Strato" })).toBeVisible();
});

test("explains an identity-provider callback failure", async ({ page }) => {
  await page.goto("/login?error=oidc_failed");

  await expect(
    page.getByRole("alert").filter({ hasText: "Single sign-on failed" })
  ).toBeVisible();
});

test("explains a single sign-on attempt that was used before", async ({ page }) => {
  await page.goto("/login?error=oidc_expired");

  await expect(
    page.getByRole("alert").filter({ hasText: "already used or has expired" })
  ).toBeVisible();
});

const ORG = "00000000-0000-0000-0000-0000000000f1";

/** Answers the lookup of `Identity lab` with these providers. */
async function mockSSO(page: Page, providers: string[]) {
  await page.route("**/api/public/sso/lookup?*", (route) => {
    const name = new URL(route.request().url()).searchParams.get("organization");
    const found = name === "Identity lab" && providers.length > 0;
    return route.fulfill({
      json: {
        organizationID: found ? ORG : null,
        providers: found ? providers.map((id) => ({ id, name: `Provider ${id}` })) : [],
      },
    });
  });
  await page.route("**/auth/oidc/**", (route) =>
    route.fulfill({ contentType: "text/html", body: "<h1>Identity provider</h1>" })
  );
}

test("a sign-in link goes straight to the only identity provider", async ({ page }) => {
  await mockSSO(page, ["p1"]);
  await page.goto("/register");
  await page.goto("/login?org=Identity+lab&next=%2Fvms");

  await expect(page).toHaveURL(new RegExp(`/auth/oidc/${ORG}/p1/authorize$`));
  expect(
    await page.evaluate(() => sessionStorage.getItem("strato.postLoginPath"))
  ).toBe("/vms");

  // Back leaves the link too, instead of bouncing forward again.
  await page.goBack();
  await expect(page).not.toHaveURL(/org=/);
});

test("a sign-in link offers the choice between several identity providers", async ({ page }) => {
  await mockSSO(page, ["p1", "p2"]);
  await page.goto("/login?org=Identity+lab");

  await expect(page.getByRole("button", { name: "Continue with Provider p1" })).toBeVisible();
  await page.getByRole("button", { name: "Continue with Provider p2" }).click();
  await expect(page).toHaveURL(new RegExp(`/auth/oidc/${ORG}/p2/authorize$`));
});

test("a sign-in link that matches nothing leaves the name to correct", async ({ page }) => {
  await mockSSO(page, ["p1"]);
  await page.goto("/login?org=Identity+lob");

  await expect(page.getByText(/No SSO providers are configured for "Identity lob"/)).toBeVisible();
  await expect(page.getByLabel("Organization")).toHaveValue("Identity lob");
});

test("a failed sign-in does not follow the link again", async ({ page }) => {
  await mockSSO(page, ["p1"]);
  await page.goto("/login?org=Identity+lab&error=oidc_failed");

  await expect(
    page.getByRole("alert").filter({ hasText: "Single sign-on failed" })
  ).toBeVisible();
  await expect(page.getByLabel("Organization")).toHaveValue("Identity lab");
});

test("a sign-in link leaves someone who is already signed in where they are", async ({ page }) => {
  let lookups = 0;
  page.on("request", (request) => {
    if (request.url().includes("/api/public/sso/lookup")) lookups += 1;
  });
  await mockSSO(page, ["p1"]);
  await page.context().addCookies([
    { name: "strato-e2e", value: "terminal", url: `http://127.0.0.1:${process.env.E2E_APP_PORT ?? 3100}` },
  ]);
  await page.goto("/login?org=Identity+lab&next=%2Fvms");

  await expect(page).toHaveURL(/\/vms$/);
  expect(lookups).toBe(0);
});
