import { describe, expect, it } from "vitest";
import { buildOIDCTrust } from "./service-account-oidc-trusts";

type TrustForm = Parameters<typeof buildOIDCTrust>[0];

const form: TrustForm = {
  provider: "github", name: "deploy", audience: "https://strato.example.com",
  repository: "owner/repo", ownerID: "123", repositoryID: "456", githubSubject: "immutable",
  scope: "branch", scopeValue: "main", gitlabIssuer: "https://gitlab.com",
  gitlabProject: "group/repo", gitlabProjectID: "789", gitlabBranch: "main",
  gitlabEnvironment: "", issuer: "https://issuer.example.com", subject: "ci:deploy", claims: "{}",
};

describe("outside OIDC trust forms", () => {
  it("builds an immutable GitHub subject with numeric identity claims", () => {
    const trust = buildOIDCTrust(form);
    expect(trust.subject).toBe("repo:owner@123/repo@456:ref:refs/heads/main");
    expect(trust.claims).toEqual({ repository_id: "456", repository_owner_id: "123" });
  });

  it("supports older GitHub subjects and environment names with colons", () => {
    const trust = buildOIDCTrust({
      ...form, githubSubject: "legacy", scope: "environment", scopeValue: "production:west",
    });
    expect(trust.subject).toBe("repo:owner/repo:environment:production%3Awest");
    expect(trust.claims?.repository_id).toBe("456");
  });

  it("builds GitLab's default subject and checks its numeric project ID", () => {
    const trust = buildOIDCTrust({ ...form, provider: "gitlab", gitlabEnvironment: "production" });
    expect(trust.subject).toBe("project_path:group/repo:ref_type:branch:ref:main");
    expect(trust.claims).toEqual({ project_id: "789", environment: "production" });
  });

  it("requires numeric IDs and exact string claims", () => {
    expect(() => buildOIDCTrust({ ...form, repositoryID: "repo-name" })).toThrow(/Numeric/);
    expect(() => buildOIDCTrust({ ...form, provider: "other", claims: '{"ok":1}' })).toThrow(/string values/);
  });
});
