import { describe, expect, it } from "vitest";

import { DEFAULT_RETENTION, retentionSeconds } from "./snapshot-retention-field";

describe("retentionSeconds", () => {
  it("omits the default and sends 0 for a snapshot kept until deleted", () => {
    expect(retentionSeconds(DEFAULT_RETENTION)).toBeUndefined();
    expect(retentionSeconds("0")).toBe(0);
    expect(retentionSeconds("86400")).toBe(86400);
  });
});
