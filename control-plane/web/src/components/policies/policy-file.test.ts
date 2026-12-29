import { describe, expect, it } from "vitest";

import { matchKnown, parsePolicyFile, policyFile } from "./policy-file";
import { emptyDraft, endText, lastDay, updateRequest, draftOf, type PolicyDraft } from "./policy-model";
import type { AccessPolicy } from "@/types/api";

const web = { type: "virtual_machine" as const, id: "vm-1", name: "web-1", project: "billing" };
const billing = { type: "project" as const, id: "p-1", name: "billing" };
const draft: PolicyDraft = {
  ...emptyDraft([billing], [web]),
  name: "billing-viewers",
  permissions: ["viewer", "vm:restart"],
};

describe("policy files", () => {
  it("names people and places the way the command line does", () => {
    expect(policyFile(draft)).toBe(
      [
        "name: billing-viewers",
        "allow:",
        "  - viewer",
        "  - vm:restart",
        "who:",
        "  - vm: billing/web-1",
        "where:",
        "  - project: billing",
        "",
      ].join("\n")
    );
  });

  it("reads back what it wrote", () => {
    const full: PolicyDraft = {
      ...draft,
      effect: "block",
      description: "Keep: this one\nfor audits",
      permissions: ["*", "vm:*"],
      everyone: true,
      who: [],
      except: [{ type: "group", id: "g-1", name: "2027" }],
      until: "2027-02-01T00:00:00Z",
      when: 'context.sourceIP == ip("10.0.0.1")\n',
    };
    expect(policyFile(full)).toContain("until: 2027-01-31\n");
    const file = parsePolicyFile(policyFile(full));
    expect(file).toEqual({
      ...full,
      except: [{ type: "group", path: "2027" }],
      where: [{ type: "project", path: "billing" }],
    });
  });

  it("writes the ID of something that shares its name", () => {
    const folder = { type: "organizational_unit", id: "f-1", name: "prod" } as const;
    const twin = { ...folder, id: "f-2" };
    const both = { ...draft, where: [folder, twin] };
    const file = parsePolicyFile(policyFile(both));
    expect(matchKnown(file.where, both.where)).toEqual([folder, twin]);
    // The other one is only in the list that the form offers.
    expect(policyFile({ ...draft, where: [folder] })).toContain("folder: prod");
    expect(policyFile({ ...draft, where: [folder] }, [twin])).toContain("folder: f-1");
  });

  it("counts a day in full", () => {
    expect(parsePolicyFile("until: 2027-01-31").until).toBe("2027-02-01T00:00:00Z");
    expect(parsePolicyFile("until: 2027-01-31T18:00:00+01:00").until).toBe("2027-01-31T17:00:00Z");
    expect(lastDay("2027-02-01T00:00:00Z")).toBe("Jan 31, 2027");
    expect(endText("2027-02-01T00:00:00Z")).toBe("the end of Jan 31, 2027");
    expect(endText("2027-01-31T17:30:00Z")).toContain("30");
  });

  it.each([
    ["allow: [viewer]\nblock: [vm:delete]", /allows or blocks/],
    ["allow: [viewer]\nwho: everyone", /Only a block/],
    ["allow: [viewer]\nexcept: [{ user: bob }]", /Only a block/],
    ["allow:\n  - vm: restart", /without a space after the colon/],
    ["who: bob", /list of names with their type/],
    ["who:\n  - user: bob\n    group: ops", /list of names with their type/],
    ["until: soon", /must be a day/],
    ["color: red", /"color" isn't a field/],
    ["- viewer", /must have fields/],
    ["name: [a", /^Line \d+: /],
    ["", /must have fields/],
  ])("explains what is wrong with %j", (text, message) => {
    expect(() => parsePolicyFile(text)).toThrow(message);
  });

  it("leaves a name that fits two for the server to sort out", () => {
    const twin = { ...web, id: "vm-2" };
    const reference = { type: "virtual_machine", path: "billing/web-1" };
    expect(matchKnown([reference], [web, web])).toEqual([web]);
    expect(matchKnown([reference], [web, twin])).toEqual([null]);
    expect(matchKnown([{ ...reference, path: "vm-2" }], [web, twin])).toEqual([twin]);
    expect(matchKnown([{ type: "sandbox", path: "billing/web-1" }], [web])).toEqual([null]);
  });
});

describe("changes to a policy", () => {
  const policy = {
    id: "1", revision: 7, name: "billing-viewers", effect: "allow", permissions: ["viewer"], everyone: false,
    who: [web], except: [], where: [billing], until: "2027-02-01T00:00:00Z",
  } as unknown as AccessPolicy;

  it("send only what changed, and null for what was taken out", () => {
    const initial = draftOf(policy);
    expect(updateRequest(policy, initial, initial)).toBeNull();
    // Another name for the same thing is no change.
    expect(updateRequest(policy, initial, { ...initial, who: [{ ...web, name: undefined }] })).toBeNull();
    expect(updateRequest(policy, initial, { ...initial, until: null, permissions: ["editor"] })).toEqual({
      revision: 7,
      permissions: ["editor"],
      until: null,
    });
  });
});
