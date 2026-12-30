"use client";

import { useState, type FormEvent } from "react";
import { Loader2, Plus, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { RowAction } from "@/components/ui/row-action";
import type {
  CreateServiceAccountOIDCTrustRequest,
  ServiceAccountOIDCTrust,
} from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import {
  useCreateServiceAccountOIDCTrust,
  useDeleteServiceAccountOIDCTrust,
  useServiceAccountOIDCTrusts,
} from "@/lib/hooks/use-project-integrations";
import { confirmAction } from "@/providers/confirmation-provider";

type Provider = "github" | "gitlab" | "other";
type Scope = "branch" | "environment";

type Form = {
  provider: Provider;
  name: string;
  audience: string;
  repository: string;
  ownerID: string;
  repositoryID: string;
  githubSubject: "immutable" | "legacy";
  scope: Scope;
  scopeValue: string;
  gitlabIssuer: string;
  gitlabProject: string;
  gitlabProjectID: string;
  gitlabBranch: string;
  gitlabEnvironment: string;
  issuer: string;
  subject: string;
  claims: string;
};

const initialForm: Form = {
  provider: "github", name: "", audience: "", repository: "", ownerID: "", repositoryID: "",
  githubSubject: "immutable", scope: "branch", scopeValue: "main",
  gitlabIssuer: "https://gitlab.com", gitlabProject: "", gitlabProjectID: "", gitlabBranch: "main",
  gitlabEnvironment: "", issuer: "", subject: "", claims: "{}",
};

export function buildOIDCTrust(form: Form): CreateServiceAccountOIDCTrustRequest {
  const name = form.name.trim();
  if (!name) throw new Error("Name is required.");
  const audience = form.audience.trim() || undefined;
  if (form.provider === "github") {
    const repository = form.repository.trim();
    const match = /^([A-Za-z0-9._-]+)\/([A-Za-z0-9._-]+)$/.exec(repository);
    if (!match) throw new Error("Repository must be OWNER/REPO.");
    const ownerID = form.ownerID.trim();
    const repositoryID = form.repositoryID.trim();
    if (!/^\d+$/.test(ownerID) || !/^\d+$/.test(repositoryID)) {
      throw new Error("Numeric owner and repository IDs are required.");
    }
    const value = form.scopeValue.trim();
    if (!value) throw new Error("Branch or environment is required.");
    const repo = form.githubSubject === "immutable"
      ? `${match[1]}@${ownerID}/${match[2]}@${repositoryID}`
      : repository;
    const context = form.scope === "branch"
      ? `ref:refs/heads/${value}`
      : `environment:${value.replaceAll(":", "%3A")}`;
    return {
      name, issuer: "https://token.actions.githubusercontent.com", audience,
      subject: `repo:${repo}:${context}`,
      claims: { repository_id: repositoryID, repository_owner_id: ownerID },
    };
  }
  if (form.provider === "gitlab") {
    const project = form.gitlabProject.trim();
    if (!/^[A-Za-z0-9._-]+(?:\/[A-Za-z0-9._-]+)+$/.test(project)) {
      throw new Error("GitLab project must be GROUP/PROJECT.");
    }
    if (!/^\d+$/.test(form.gitlabProjectID.trim())) throw new Error("Numeric GitLab project ID is required.");
    const branch = form.gitlabBranch.trim();
    if (!branch) throw new Error("GitLab branch is required for its default subject.");
    return {
      name, issuer: form.gitlabIssuer.trim(), audience,
      subject: `project_path:${project}:ref_type:branch:ref:${branch}`,
      claims: {
        project_id: form.gitlabProjectID.trim(),
        ...(form.gitlabEnvironment.trim() ? { environment: form.gitlabEnvironment.trim() } : {}),
      },
    };
  }
  let claims: Record<string, string>;
  try {
    const parsed: unknown = JSON.parse(form.claims || "{}");
    if (parsed === null || Array.isArray(parsed) || typeof parsed !== "object" ||
        Object.values(parsed).some((value) => typeof value !== "string")) throw new Error();
    claims = parsed as Record<string, string>;
  } catch {
    throw new Error("Extra claims must be a JSON object with string values.");
  }
  if (!form.issuer.trim() || !form.subject.trim()) throw new Error("Issuer and subject are required.");
  return { name, issuer: form.issuer.trim(), audience, subject: form.subject.trim(), claims };
}

function shellQuote(value: string) {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

export function oidcWorkflowSnippet(trust: ServiceAccountOIDCTrust, provider: Provider) {
  const account = trust.serviceAccountId;
  if (provider === "github") {
    const environment = /:environment:(.+)$/.exec(trust.subject)?.[1].replaceAll("%3A", ":");
    const environmentLine = environment ? `    environment: ${JSON.stringify(environment)}\n` : "";
    return `permissions:\n  id-token: write\njobs:\n  deploy:\n${environmentLine}    runs-on: ubuntu-latest\n    steps:\n      - run: |\n          strato login --server "$STRATO_SERVER" \\\n            --service-account ${account} \\\n            --oidc-audience ${shellQuote(trust.audience)}`;
  }
  if (provider === "gitlab") {
    const environmentLine = trust.claims.environment
      ? `  environment: ${JSON.stringify(trust.claims.environment)}\n` : "";
    return `deploy:\n${environmentLine}  id_tokens:\n    STRATO_OIDC_TOKEN:\n      aud: ${JSON.stringify(trust.audience)}\n  script:\n    - strato login --server "$STRATO_SERVER" --service-account ${account} --oidc-token-env STRATO_OIDC_TOKEN`;
  }
  return `# Request an outside token with audience ${trust.audience}\nstrato login --server "$STRATO_SERVER" --service-account ${account} --oidc-token-file "$OIDC_TOKEN_FILE"`;
}

export function ServiceAccountOIDCTrusts({ accountId, canManage }: { accountId: string; canManage: boolean }) {
  const query = useServiceAccountOIDCTrusts(accountId);
  const create = useCreateServiceAccountOIDCTrust(accountId);
  const remove = useDeleteServiceAccountOIDCTrust(accountId);
  const [form, setForm] = useState<Form>(initialForm);
  const [created, setCreated] = useState<{ trust: ServiceAccountOIDCTrust; provider: Provider } | null>(null);
  const trusts = query.data ?? [];
  const change = <K extends keyof Form>(key: K, value: Form[K]) => setForm((old) => ({ ...old, [key]: value }));
  let preview = "Complete the fields to preview the exact subject.";
  try { preview = buildOIDCTrust({ ...form, name: form.name || "preview" }).subject; } catch { /* Incomplete form. */ }

  const handleAdd = async (event: FormEvent) => {
    event.preventDefault();
    try {
      const trust = await create.mutateAsync(buildOIDCTrust(form));
      setCreated({ trust, provider: form.provider });
      setForm(initialForm);
      toast.success("OIDC trust added");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to add OIDC trust"));
    }
  };
  const handleRemove = async (trust: ServiceAccountOIDCTrust) => {
    const confirmed = await confirmAction({
      title: "Remove OIDC trust",
      description: `Remove "${trust.name}"? Strato tokens issued through this trust stop working immediately.`,
      confirmLabel: "Remove",
    });
    if (!confirmed) return;
    try {
      await remove.mutateAsync(trust.id);
      if (created?.trust.id === trust.id) setCreated(null);
      toast.success("OIDC trust removed");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to remove OIDC trust"));
    }
  };

  return <section className="space-y-4 border-t pt-5" aria-label="Outside OIDC trusts">
    <div>
      <h3 className="font-medium">Outside OIDC trusts</h3>
      <p className="text-sm text-muted-foreground">CI jobs matching one of these identities can request a short-lived Strato token.</p>
    </div>
    <QueryErrorNotice resource="OIDC trusts" error={query.error} hasData={query.data !== undefined} onRetry={() => void query.refetch()} />
    {(!query.isError || query.data) && (query.isLoading
      ? <p className="text-sm text-muted-foreground">Loading trusts…</p>
      : trusts.length === 0
        ? <p className="text-sm text-muted-foreground">No outside issuers trusted yet.</p>
        : <ul className="space-y-2">{trusts.map((trust) => <li key={trust.id} className="rounded-md border p-3 text-sm">
            <div className="flex items-start justify-between gap-2">
              <div className="min-w-0 space-y-1">
                <p className="font-medium">{trust.name}</p>
                <p className="break-all font-mono text-xs">{trust.subject}</p>
                <p className="text-xs text-muted-foreground">{trust.issuer} · Last used: {trust.lastUsedAt ? new Date(trust.lastUsedAt).toLocaleString() : "Never"}</p>
                <p className="break-all text-xs">Audience: <code>{trust.audience}</code></p>
                {Object.keys(trust.claims).length > 0 && <div className="text-xs">
                  <span>Extra claims:</span>
                  <ul className="ml-4 list-disc">{Object.entries(trust.claims).sort(([a], [b]) => a.localeCompare(b)).map(([key, value]) =>
                    <li key={key} className="break-all"><code>{key}</code>: <code>{value}</code></li>)}</ul>
                </div>}
              </div>
              {canManage && <RowAction icon={Trash2} label={`Remove OIDC trust ${trust.name}`} title="Remove" destructive onClick={() => void handleRemove(trust)} busy={remove.isPending && remove.variables === trust.id} />}
            </div>
          </li>)}</ul>)}
    {created && <div className="space-y-2 rounded-md border p-3 text-sm">
      <p className="font-medium">Workflow for {created.trust.name}</p>
      <p className="text-xs text-muted-foreground">Set STRATO_SERVER to your control plane URL. The service account ID and audience are filled in.</p>
      <pre className="whitespace-pre-wrap break-words rounded bg-muted p-3 text-xs"><code>{oidcWorkflowSnippet(created.trust, created.provider)}</code></pre>
    </div>}
    {canManage && <form onSubmit={handleAdd} className="space-y-3 rounded-md border p-4">
      <h4 className="font-medium">Add a trust</h4>
      <Field id="oidc-provider" label="Issuer type" info="Choose a CI provider to build its exact subject, or enter the issuer and subject yourself.">
        <select id="oidc-provider" className="h-9 w-full rounded-md border bg-background px-3 text-sm" value={form.provider} onChange={(event) => change("provider", event.target.value as Provider)}>
          <option value="github">GitHub Actions</option><option value="gitlab">GitLab CI</option><option value="other">Other issuer</option>
        </select>
      </Field>
      <div className="grid gap-3 sm:grid-cols-2">
        <Field id="oidc-name" label="Trust name"><Input id="oidc-name" value={form.name} onChange={(event) => change("name", event.target.value)} required /></Field>
        <Field id="oidc-audience" label="Audience" info="Leave empty to use the control plane's public origin. Your CI job must request this exact audience."><Input id="oidc-audience" value={form.audience} onChange={(event) => change("audience", event.target.value)} placeholder="Control plane public origin" /></Field>
      </div>
      {form.provider === "github" && <>
        <Field id="oidc-repository" label="Repository" info="Enter OWNER/REPO, using the repository path shown on GitHub."><Input id="oidc-repository" value={form.repository} onChange={(event) => change("repository", event.target.value)} placeholder="owner/repo" required /></Field>
        <div className="grid gap-3 sm:grid-cols-2">
          <Field id="oidc-owner-id" label="Numeric owner ID" info="Read owner.id from the GitHub repository API response for /repos/OWNER/REPO. This ID survives an owner name change."><Input id="oidc-owner-id" inputMode="numeric" value={form.ownerID} onChange={(event) => change("ownerID", event.target.value)} required /></Field>
          <Field id="oidc-repo-id" label="Numeric repository ID" info="Read id from the GitHub repository API response for /repos/OWNER/REPO. This ID survives a repository rename."><Input id="oidc-repo-id" inputMode="numeric" value={form.repositoryID} onChange={(event) => change("repositoryID", event.target.value)} required /></Field>
        </div>
        <Field id="oidc-subject-format" label="Subject format" info="New GitHub repositories use immutable IDs in the subject. Older repositories can opt in. Choose legacy if your token's sub has no @IDs.">
          <select id="oidc-subject-format" className="h-9 w-full rounded-md border bg-background px-3 text-sm" value={form.githubSubject} onChange={(event) => change("githubSubject", event.target.value as Form["githubSubject"])}>
            <option value="immutable">Immutable IDs</option><option value="legacy">Legacy path</option>
          </select>
        </Field>
        <div className="grid gap-3 sm:grid-cols-2">
          <Field id="oidc-scope" label="Limit to"><select id="oidc-scope" className="h-9 w-full rounded-md border bg-background px-3 text-sm" value={form.scope} onChange={(event) => setForm((old) => ({ ...old, scope: event.target.value as Scope, scopeValue: event.target.value === "branch" ? "main" : "" }))}><option value="branch">Branch</option><option value="environment">Environment</option></select></Field>
          <Field id="oidc-scope-value" label={form.scope === "branch" ? "Branch" : "Environment"}><Input id="oidc-scope-value" value={form.scopeValue} onChange={(event) => change("scopeValue", event.target.value)} required /></Field>
        </div>
      </>}
      {form.provider === "gitlab" && <>
        <Field id="oidc-gitlab-issuer" label="GitLab issuer" info="Use the HTTPS origin of your GitLab instance. Its host must be allowed by the Strato operator."><Input id="oidc-gitlab-issuer" value={form.gitlabIssuer} onChange={(event) => change("gitlabIssuer", event.target.value)} required /></Field>
        <div className="grid gap-3 sm:grid-cols-2">
          <Field id="oidc-gitlab-project" label="Project path"><Input id="oidc-gitlab-project" value={form.gitlabProject} onChange={(event) => change("gitlabProject", event.target.value)} placeholder="group/project" required /></Field>
          <Field id="oidc-gitlab-id" label="Numeric project ID" info="Find the project ID on GitLab's project overview. It survives path changes."><Input id="oidc-gitlab-id" inputMode="numeric" value={form.gitlabProjectID} onChange={(event) => change("gitlabProjectID", event.target.value)} required /></Field>
        </div>
        <div className="grid gap-3 sm:grid-cols-2">
          <Field id="oidc-gitlab-branch" label="Branch"><Input id="oidc-gitlab-branch" value={form.gitlabBranch} onChange={(event) => change("gitlabBranch", event.target.value)} required /></Field>
          <Field id="oidc-gitlab-environment" label="Environment (optional)" info="When set, the GitLab job must name this environment. It is checked as an extra token claim."><Input id="oidc-gitlab-environment" value={form.gitlabEnvironment} onChange={(event) => change("gitlabEnvironment", event.target.value)} /></Field>
        </div>
      </>}
      {form.provider === "other" && <>
        <Field id="oidc-issuer" label="Issuer"><Input id="oidc-issuer" value={form.issuer} onChange={(event) => change("issuer", event.target.value)} placeholder="https://issuer.example.com" required /></Field>
        <Field id="oidc-subject" label="Subject"><Input id="oidc-subject" value={form.subject} onChange={(event) => change("subject", event.target.value)} required /></Field>
        <Field id="oidc-claims" label="Extra claims (JSON)" info="Only exact string values are supported, up to 16 claims."><textarea id="oidc-claims" className="min-h-20 w-full rounded-md border bg-background p-2 font-mono text-sm" value={form.claims} onChange={(event) => change("claims", event.target.value)} /></Field>
      </>}
      <div className="space-y-1"><p className="text-xs font-medium">Exact subject</p><code className="block break-all rounded bg-muted p-2 text-xs">{preview}</code></div>
      <Button type="submit" disabled={create.isPending}>{create.isPending ? <Loader2 className="size-4 animate-spin" /> : <Plus className="size-4" />} Add trust</Button>
    </form>}
  </section>;
}
