// Run separately from the mock API suite with "bun run test:device-session".
// Use a disposable, self-registration-enabled control plane on 127.0.0.1:58083
// with HTTP_TLS_ENABLED=true, WEBAUTHN_RELYING_PARTY_ID=strato.test and
// WEBAUTHN_RELYING_PARTY_ORIGIN=https://strato.test:58443. Creates two users.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, X509Certificate } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chromium, expect } from "@playwright/test";

// Chrome ignores DBSC on certificate errors. Pin this test certificate in a
// temporary profile without adding a trust root to the developer's machine.
function certificate() {
  const dir = mkdtempSync(join(tmpdir(), "strato-dbsc-"));
  try {
    execFileSync("openssl", [
      "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
      "-subj", "/CN=strato.test", "-keyout", "key.pem", "-out", "cert.pem",
    ], { cwd: dir, stdio: "ignore" });
    return { key: readFileSync(join(dir, "key.pem")), cert: readFileSync(join(dir, "cert.pem")) };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const tls = certificate();
const spki = new X509Certificate(tls.cert).publicKey.export({ type: "spki", format: "der" });
const pin = createHash("sha256").update(spki).digest("base64");
const companion = "__Host-strato-dbsc";
const server = https.createServer(tls, (req, res) => {
  if (req.url === "/") {
    res.writeHead(200, { "content-type": "text/html" });
    res.end("<title>Strato session test</title>");
    return;
  }
  const upstream = http.request({
    host: "127.0.0.1", port: 58083, path: req.url, method: req.method, headers: req.headers,
  }, (response) => {
    // Accelerate browser expiration only. The server still verifies real proofs.
    const cookies = response.headers["set-cookie"];
    if (cookies) {
      response.headers["set-cookie"] = cookies.map((value) =>
        value.startsWith(companion + "=") ? value.replace(/Max-Age=590/i, "Max-Age=7") : value
      );
    }
    res.writeHead(response.statusCode, response.headers);
    response.pipe(res);
  });
  upstream.on("error", () => res.writeHead(502).end());
  req.pipe(upstream);
});

async function checkSession(enabled) {
  const context = await chromium.launchPersistentContext("", {
    channel: "chrome",
    args: [
      "--host-resolver-rules=MAP strato.test 127.0.0.1",
      "--no-proxy-server",
      "--ignore-certificate-errors-spki-list=" + pin,
      enabled ? "--enable-features=EnableBoundSessionCredentialsSoftwareKeysForManualTesting"
        : "--disable-features=DeviceBoundSessions",
    ],
  });
  try {
    const page = await context.newPage();
    const cdp = await context.newCDPSession(page);
    await cdp.send("Network.enable");
    await cdp.send("Network.enableDeviceBoundSessions", { enable: true });
    let renewals = 0;
    cdp.on("Network.deviceBoundSessionEventOccurred", (event) => {
      if (event.refreshEventDetails?.refreshResult === "Refreshed") renewals++;
    });
    await cdp.send("WebAuthn.enable");
    await cdp.send("WebAuthn.addVirtualAuthenticator", { options: {
      protocol: "ctap2", transport: "internal", hasResidentKey: true,
      hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true,
    } });
    await page.goto("https://strato.test:58443/");
    await page.evaluate(async () => {
      const username = "fixture" + Date.now();
      async function post(path, body) {
        const response = await fetch(path, {
          method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
        });
        if (!response.ok) throw Error(path + " returned " + response.status);
        return response.json();
      }
      await post("/api/users/register", {
        username, displayName: "Disposable Test", email: username + "@example.com",
      });
      const { options } = await post("/auth/register/begin", { username });
      const publicKey = PublicKeyCredential.parseCreationOptionsFromJSON(options);
      const credential = await navigator.credentials.create({ publicKey });
      await post("/auth/register/finish", {
        challenge: options.challenge, response: credential.toJSON(), transports: credential.response.getTransports(),
      });
    });
    const hasCompanion = async () => (await context.cookies()).some((cookie) => cookie.name === companion);
    const session = () => page.evaluate(async () => (await fetch("/auth/session")).status);
    if (enabled) {
      await expect.poll(hasCompanion).toBe(true);
      // A second renewal exercises Chrome's cached-challenge behavior.
      await expect.poll(async () => {
        assert.equal(await session(), 200);
        return renewals;
      }, { timeout: 25000, intervals: [1000] }).toBeGreaterThanOrEqual(2);
    }
    assert.equal(await session(), 200);
    assert.equal(await hasCompanion(), enabled);
    assert.equal(await page.evaluate(async () => (await fetch("/auth/logout", { method: "POST" })).status), 200);
    assert.equal(await session(), 401);
    assert.equal(await hasCompanion(), false);
    console.log("Chrome", context.browser().version(), enabled ? "DBSC renewal passed" : "fallback passed");
  } finally {
    await context.close();
  }
}

server.listen(58443, "127.0.0.1");
await once(server, "listening");
try {
  await checkSession(true);
  await checkSession(false);
} finally {
  server.close();
}
