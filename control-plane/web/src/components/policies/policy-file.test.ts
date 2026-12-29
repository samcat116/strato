import { describe, expect, it } from "vitest";

import { matchKnown, parsePolicyFile, policyFile } from "./policy-file";
import {
  createRequest, emptyDraft, endText, labelPrincipal, lastDay, updateRequest, draftOf, type PolicyDraft,
} from "./policy-model";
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

  it("writes labels the way people read them, and reads them back", () => {
    const team = labelPrincipal({ key: "team", value: "payments" });
    const production = { type: "organizational_unit" as const, id: "f-1", name: "production" };
    const labeled: PolicyDraft = {
      ...draft,
      effect: "block",
      who: [team, web],
      except: [labelPrincipal({ key: "on=call" })],
      where: [
        { ...production, labels: [{ key: "class", value: "restricted" }], sameLabels: ["team", "on=call", "a\\b"] },
        { ...production, labels: [{ key: "class", value: "secret" }, { key: "audited" }] },
        billing,
      ],
      unlabeled: "allow",
    };
    const text = policyFile(labeled);
    expect(text).toContain("who:\n  - label: team=payments\n  - vm: billing/web-1\nexcept:\n");
    expect(text).toContain(
      "  - folder: production\n    label: class=restricted\n    same-label:\n      - team\n      - on=call\n      - a\\b\n" +
        "  - folder: production\n    label:\n      - class=secret\n      - audited\n" +
        "  - project: billing\nunlabeled: allow\n"
    );
    const file = parsePolicyFile(text);
    expect(file.unlabeled).toBe("allow");
    expect(matchKnown(file.who, [web])).toEqual(labeled.who);
    expect(matchKnown(file.except, [])).toEqual(labeled.except);
    expect(matchKnown(file.where, labeled.where)).toEqual(labeled.where);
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
    ["block: [viewer]\nwhere: [{ project: a, label: x }]", /unlabeled: block/],
    ["block: [viewer]\nwhere: [{ project: a }]\nunlabeled: block", /only for a block with a label/],
    ["allow: [viewer]\nwhere: [{ project: a, label: { x: y } }]", /takes a label such as/],
    ["allow: [viewer]\nwho: [{ label: =x }]", /isn't a label/],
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

  it("say what a block does without the label as long as a label narrows it", () => {
    const team = { key: "team", value: "payments" };
    const saved = {
      ...policy, effect: "block", who: [{ type: "label", id: "made-from-it", name: "team=payments", ...team }],
      where: [{ ...billing, labels: [team] }], unlabeled: "allow",
    } as unknown as AccessPolicy;
    const initial = draftOf(saved);
    expect(updateRequest(saved, initial, { ...initial, who: [labelPrincipal(team)] })).toBeNull();
    expect(updateRequest(saved, initial, { ...initial, where: [billing] })).toEqual({
      revision: 7, where: [{ type: "project", id: "p-1" }], unlabeled: null,
    });
    const added = { ...initial, unlabeled: null };
    expect(createRequest(added)).toMatchObject({
      who: [{ type: "label", ...team }], where: [{ type: "project", id: "p-1", labels: [team] }], unlabeled: "block",
    });
    expect(createRequest({ ...added, effect: "allow" })).not.toHaveProperty("unlabeled");
  });
});
