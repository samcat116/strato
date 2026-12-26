import { describe, expect, it } from "vitest";
import type { WorkloadIdentity, WorkloadIdentityHost } from "@/types/api";
import { hostNote, identityProblem, roleText } from "./identity";

const NOW = Date.parse("2026-12-26T12:00:00Z");

const vm = (over: Partial<WorkloadIdentity> = {}) =>
  ({
    id: "vm",
    kind: "vm",
    group: "certificate",
    name: "db-1",
    status: "Running",
    roles: [],
    spiffeIds: [{ registrationId: "vm", spiffeId: "spiffe://strato.example/vm/1" }],
    certificateSpiffeId: "spiffe://org-1.strato.example/vm/1",
    certificateNameOutdated: false,
    guestIdentityEnabled: true,
    ...over,
  }) as WorkloadIdentity;

describe("identityProblem", () => {
  it("says when nothing can use a service account", () => {
    const account = vm({ kind: "service_account", certificateSpiffeId: undefined, spiffeIds: [] });
    expect(identityProblem(account, NOW)).toBe("No SPIFFE ID, so nothing can use it");
  });

  it("looks at the identity daemon only while the VM has certificates", () => {
    expect(identityProblem(vm({ guestIdentityEnabled: false }), NOW)).toBe(
      "No identity daemon, so it gets no certificate"
    );
    expect(
      identityProblem(vm({ guestIdentityEnabled: false, certificateSpiffeId: undefined }), NOW)
    ).toBeUndefined();
  });

  it("names a certificate left over from another organization first", () => {
    expect(
      identityProblem(vm({ certificateNameOutdated: true, guestIdentityEnabled: false }), NOW)
    ).toBe("Certificate is for another organization");
  });
});

describe("roleText", () => {
  it("doesn't hide a role held outside the organization", () => {
    expect(roleText({ nodeType: "project", roleId: "r", roleName: "editor" })).toBe(
      "Editor on something in another organization"
    );
  });
});

describe("hostNote", () => {
  const host = (over: Partial<WorkloadIdentityHost>) =>
    ({ id: "h", name: "host-1", status: "online", guests: 3, certificates: 2, ...over }) as WorkloadIdentityHost;
  const health = {
    refused: 0,
    waiting: 0,
    expiring: 0,
    failing: 0,
    disconnected: 0,
    incompatible: 0,
    needingAttention: 0,
  };

  it("puts the worst problem first", () => {
    expect(
      hostNote(
        host({ health: { ...health, refused: 1, disconnected: 2, needingAttention: 2 } })
      )
    ).toEqual({ text: "1 guest can't get a certificate", warning: true });
  });

  it("doesn't call certificates current on a host that said nothing", () => {
    expect(hostNote(host({ health }))).toEqual({
      text: "Every certificate is current",
      warning: false,
    });
    expect(hostNote(host({ health: { ...health, waiting: 1 } }))).toEqual({
      text: "1 guest waiting for a certificate",
      warning: false,
    });
    expect(hostNote(host({ health: undefined })).text).toBe("Nothing reported yet");
    expect(hostNote(host({ status: "offline", health })).warning).toBe(true);
  });
});
