import { describe, expect, it } from "vitest";

import { changedFields } from "./changed-fields";

describe("changedFields", () => {
  it("returns only what differs, including cleared values", () => {
    expect(
      changedFields(
        { name: "web", description: "old", ttl: 60 as number | undefined },
        { name: "web", description: "", ttl: undefined }
      )
    ).toEqual({ description: "", ttl: undefined });
  });

  it("compares nested values by content", () => {
    const initial = { healthCheck: { enabled: true, interval: 5 } };

    expect(
      changedFields(initial, { healthCheck: { enabled: true, interval: 5 } })
    ).toEqual({});
    expect(
      changedFields(initial, { healthCheck: { enabled: true, interval: 6 } })
    ).toEqual({ healthCheck: { enabled: true, interval: 6 } });
  });
});
