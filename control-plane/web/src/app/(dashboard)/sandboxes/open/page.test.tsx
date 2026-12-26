import { describe, expect, it } from "vitest";

import { SandboxPreviewLauncher } from "@/components/sandboxes/sandbox-preview-launcher";
import OpenSandboxPort from "./page";

const id = "0c7b8a52-3f0e-4c55-9d5e-6f1f0b8f2a11";

async function launches(params: { sandbox?: string; port?: string }) {
  const page = await OpenSandboxPort({ searchParams: Promise.resolve(params) });
  return page.type === SandboxPreviewLauncher;
}

describe("OpenSandboxPort", () => {
  it("opens a port of a sandbox and nothing else", async () => {
    expect(await launches({ sandbox: id, port: "3000" })).toBe(true);
    for (const sandbox of [undefined, "", "..", `${id}/stop#`, `${id}/stop?`, `${id}\n`]) {
      expect(await launches({ sandbox, port: "3000" })).toBe(false);
    }
    expect(await launches({ sandbox: id, port: "3000/../stop" })).toBe(false);
  });
});
