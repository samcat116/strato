import { expect, test, type Page } from "@playwright/test";

// Passkeys belong to a domain, and an IP address isn't one.
const appPort = Number(process.env.E2E_APP_PORT ?? 3_100);
test.use({ baseURL: `http://localhost:${appPort}` });

const CHALLENGE = "c3RyYXRvLXBhc3NrZXktZTJlLWNoYWxsZW5nZQ";
const USER = { id: "e2e-user", username: "ada", displayName: "Ada" };

/**
 * A device that holds passkeys, and a control plane that answers the passkey
 * ceremonies like the real one. Returns the usernames that sign-in was asked for.
 */
async function setUp(page: Page, device: { storesAccounts: boolean }) {
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", {
    options: {
      protocol: "ctap2",
      transport: "internal",
      hasResidentKey: device.storesAccounts,
      hasUserVerification: true,
      isUserVerified: true,
      automaticPresenceSimulation: true,
    },
  });

  let credentialID: string | undefined;
  let signedIn = false;
  const attempts: (string | null)[] = [];
  await page.route("**/auth/session", (route) =>
    signedIn
      ? route.fulfill({ json: { user: USER } })
      : route.fulfill({ status: 401, json: { reason: "Not authenticated" } })
  );
  await page.route("**/api/public/registration", (route) =>
    route.fulfill({ json: { selfRegistrationEnabled: true, bootstrapRequired: false } })
  );
  await page.route("**/api/users/register", (route) => route.fulfill({ json: USER }));
  await page.route("**/auth/register/begin", (route) =>
    route.fulfill({
      json: {
        options: {
          challenge: CHALLENGE,
          rp: { id: "localhost", name: "Strato" },
          user: { id: "ZTJlLXVzZXI", name: USER.username, displayName: USER.displayName },
          pubKeyCredParams: [{ type: "public-key", alg: -7 }],
          timeout: 60_000,
          attestation: "none",
          authenticatorSelection: { residentKey: "preferred", requireResidentKey: false },
          excludeCredentials: [],
        },
      },
    })
  );
  await page.route("**/auth/register/finish", (route) => {
    credentialID = route.request().postDataJSON().response.id;
    return route.fulfill({ json: { success: true, user: USER, credentialID } });
  });
  await page.route("**/auth/login/begin", (route) => {
    const username: string | null = route.request().postDataJSON().username ?? null;
    attempts.push(username);
    return route.fulfill({
      json: {
        options: {
          challenge: CHALLENGE,
          rpId: "localhost",
          timeout: 60_000,
          allowCredentials: username ? [{ type: "public-key", id: credentialID }] : [],
        },
      },
    });
  });
  await page.route("**/auth/login/finish", (route) => {
    expect(route.request().postDataJSON().response.id).toBe(credentialID);
    signedIn = true;
    return route.fulfill({ json: { success: true, user: USER } });
  });
  return { attempts, isRegistered: () => credentialID !== undefined };
}

/** Creates the account with a passkey and comes back to the sign-in page. */
async function register(page: Page, isRegistered: () => boolean) {
  await page.goto("/register");
  await page.getByLabel("Username").fill(USER.username);
  await page.getByLabel("Email").fill("ada@example.com");
  await page.getByLabel("Display name").fill(USER.displayName);
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByRole("button", { name: "Create passkey" }).click();
  await expect.poll(isRegistered).toBe(true);
  await page.goto("/login");
}

test("a new passkey signs in without the username", async ({ page }) => {
  const { attempts, isRegistered } = await setUp(page, { storesAccounts: true });
  await register(page, isRegistered);

  await page.getByRole("button", { name: "Sign in with Passkey" }).click();

  await expect(page.getByText("Login successful")).toBeVisible();
  expect(attempts).toEqual([null]);
});

test("a passkey that needs the username leads to that way of signing in", async ({ page }) => {
  const { attempts, isRegistered } = await setUp(page, { storesAccounts: false });
  await register(page, isRegistered);

  await page.getByRole("button", { name: "Sign in with Passkey" }).click();

  await expect(
    page.getByRole("alert").filter({ hasText: "only work together with your username" })
  ).toBeVisible();
  await expect(page.getByLabel("Username")).toBeFocused();
  await page.keyboard.type(USER.username);
  await page.keyboard.press("Enter");

  await expect(page.getByText("Login successful")).toBeVisible();
  expect(attempts).toEqual([null, USER.username]);
});
