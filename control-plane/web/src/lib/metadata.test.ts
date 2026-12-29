import { describe, expect, it } from "vitest";
import { formatMetadataFilter, matchesFilters, parseMetadataFilter } from "./metadata";

describe("metadata filters", () => {
  it.each(["label:team", "label:team=web", "label:team=", "annotation:url=https://a/?b=c", "!label:team"])(
    "reads and writes %s",
    (text) => {
      const filter = parseMetadataFilter(text);
      expect(filter && formatMetadataFilter(filter)).toBe(text);
    }
  );

  it("keeps an equals sign or a backslash that belongs to the key", () => {
    const filter = { kind: "annotation" as const, key: "a=b\\c", value: "1=1" };
    expect(formatMetadataFilter(filter)).toBe(String.raw`annotation:a\=b\\c=1=1`);
    expect(parseMetadataFilter(formatMetadataFilter(filter))).toEqual(filter);
    expect(parseMetadataFilter(String.raw`!label:a\=b`)).toEqual({ kind: "label", key: "a=b", missing: true });
  });

  it.each(["", "team=web", "tag:team=web", "label:", "label:=web", "!label:team=web"])(
    "refuses %j, as the API does",
    (text) => expect(parseMetadataFilter(text)).toBeNull()
  );

  it("needs every condition to hold", () => {
    const resource = { labels: { team: "web", empty: "" }, annotations: { owner: "Kim" } };
    const matches = (...texts: string[]) =>
      matchesFilters(resource, texts.map((text) => parseMetadataFilter(text)!));

    expect(matches("label:team=web", "annotation:owner")).toBe(true);
    expect(matches("label:team=web", "label:owner")).toBe(false);
    expect(matches("label:empty=")).toBe(true);
    expect(matches("label:team=")).toBe(false);
    expect(matches("!annotation:team")).toBe(true);
    expect(matches("label:toString")).toBe(false);
    expect(matchesFilters({}, [{ kind: "label", key: "team", missing: true }])).toBe(true);
  });
});
