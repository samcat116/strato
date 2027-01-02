# Sign in from CI with OIDC

Use an outside OIDC identity to give a CI job a short-lived service account
token. The job keeps no Strato API key. Give each purpose its own service account
and only the project permissions it needs. A trust should match one repository
and a protected branch or deployment environment, never every job in a
repository. A branch name is useful only when branch protection prevents
untrusted changes from reaching that branch.

These examples use `https://strato.example.com` as the control plane's public
origin. Replace it and the sample IDs with values from your deployment. The
control plane must reach the issuer's HTTPS discovery and signing key endpoints;
the CI job must reach the control plane. [Install the CLI](./getting-started.md#install-the-cli)
on your workstation and sign in as a project policy administrator before setup.
The UI has the same trust controls under **Project integrations → Service
accounts → Identities**.

Outside OIDC trusts are for the Strato API. They do not create an S3 role.
The API accepts a token whose audiences include the configured one. Request
separate tokens for each service.

## Use a bucket from a SPIFFE workload

A workload registered to a service account can call its site's S3 gateway
directly. The gateway needs HTTPS access to Strato's discovery document and
signing keys, with the same issuer URL configured in SPIRE and Strato. The
job needs HTTPS access to the gateway for both S3 and STS. Use a gateway
with temporary credentials enabled and RSA signing keys. Use the configured
trust chain for private CAs.

**Upgrade before granting access.** Accounts, keys, buckets and VM roles use
`storage/object-storage-v5` in either upgrade order. Before the first service
grant, upgrade all control-plane replicas and all potential gateway managers.
Reconnect managers to negotiate `storage/service-bucket-roles-v1` alongside v5.
A grant or access change returns HTTP 409 without a capable manager. Earlier
development builds offering only v6 need a coordinated update of both peers.

**Before rollback**, revoke all service grants while both peers support them.
Wait until each site disappears from `strato service-account buckets show`
and verify removal on the gateway. Older control planes cannot track these
roles or registration changes. If a manager downgrades unexpectedly, restore
the upgraded peers immediately. The upgraded API reports an error for affected
sites and queues revocations. Old policies can still grant access until cleanup
succeeds. Keep the service account and gateway under management until then.
Remove grants for a bucket before deleting it. To prevent reuse of a name still
in an old policy, deletion waits for service role changes in that gateway
account to settle.

In **Project integrations → Service accounts → Identities**, register the
workload's SPIFFE ID. Under **Bucket access**, choose a bucket and set its
access. All supported local SPIFFE registrations of this account, including
later additions, share the grant. GitHub Actions and GitLab OIDC tokens
cannot assume these roles. Use a dedicated account for each workload.

A caller needs `iam:setPolicy` on the project, read access to the service
account, and the same bucket permissions as for creating an access key.
System administrator accounts retain their additional protection.

```sh
strato service-account buckets grant "$SERVICE_ACCOUNT" "$BUCKET_ID"
# Add --write to allow writes and deletes too.
strato service-account buckets show "$SERVICE_ACCOUNT"
```

Each site has its own role ARN and endpoint. Wait for `ready`, then copy
the AWS environment from that site. Configure the workload's SPIFFE client
to keep a file containing the raw JWT-SVID for audience
`strato-object-storage` up to date. Restrict it to the job. In a clean
environment with no static AWS credentials, an SDK with web identity and
service endpoint support can use these variables directly.

```sh
export AWS_ROLE_ARN="$ROLE_ARN"
export AWS_WEB_IDENTITY_TOKEN_FILE=/run/secrets/storage.jwt
export AWS_ENDPOINT_URL_STS="$SITE_ENDPOINT"
export AWS_ENDPOINT_URL_S3="$SITE_ENDPOINT"
export AWS_REGION=us-east-1
aws s3api list-objects-v2 --bucket "$BUCKET_NAME"
```

Use an S3 request to check access. RGW 20.2.6 does not provide
`GetCallerIdentity`. A tool that requires that call can fail before trying S3.

```sh
strato service-account buckets revoke "$SERVICE_ACCOUNT" "$BUCKET_ID"
```

Adding or removing an eligible local SPIFFE identity changes the role ARN
at every affected site. Removing a bucket grant changes the ARN at that
site, including for workloads using its other buckets. Run
`strato service-account buckets show "$SERVICE_ACCOUNT"` again. Once a site
is ready, update `AWS_ROLE_ARN` and restart clients that read it only at startup.
Changing the JWT-SVID file alone cannot update the configured ARN.
The agent removes superseded roles during reconciliation.
A disconnected gateway may still accept calls. Treat issued credentials as
potentially usable through expiry until revocation has been verified on the
deployed gateway.

## GitHub Actions

1. Create a repository and protect its `main` branch in GitHub. In Strato,
   create or select a project. Get the numeric GitHub owner and repository IDs
   from `gh api repos/OWNER/REPO --jq '{owner_id: .owner.id, repository_id: .id}'`.
   GitHub's [OIDC subject format](https://docs.github.com/en/actions/reference/security/oidc)
   depends on when the repository was created or whether it opted in to
   immutable subjects. Use the exact format in its token: newer repositories
   use `repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main`; older ones may
   use `repo:OWNER/REPO:ref:refs/heads/main`. Keep the numeric claims in either
   case so a renamed or reused path cannot silently transfer access.
2. Create an account and grant it a project policy. This read-only example
   allows the seeded `viewer` permissions. Save the returned ID as
   `SERVICE_ACCOUNT`.

   ```bash
   printf '%s\n' '{"name":"ci-reader"}' > account.json
   strato service-account create "$PROJECT_ID" --file account.json -o json
   strato policy create ci-reader-viewer --allow viewer \
     --who "service-account/$SERVICE_ACCOUNT" --where "project/$PROJECT_ID"
   ```

3. Add a trust. This example uses the immutable subject. For a legacy subject,
   remove the `@ID` parts but keep both numeric claims. Replace the IDs with
   those from step 1. The trust's audience defaults to the public origin.

   ```json
   {
     "name": "github-main",
     "issuer": "https://token.actions.githubusercontent.com",
     "subject": "repo:OWNER@123/REPO@456:ref:refs/heads/main",
     "claims": { "repository_owner_id": "123", "repository_id": "456" }
   }
   ```

   Save that JSON as `github-trust.json`, then run:

   ```bash
   strato service-account add-oidc-trust "$SERVICE_ACCOUNT" --file github-trust.json
   ```

4. Add repository variables `STRATO_SERVER` and `STRATO_SERVICE_ACCOUNT` in
   GitHub, with the control plane URL and account ID. Commit this complete
   workflow as `.github/workflows/strato-read.yml` on the protected branch.
   The runner needs a Linux x86-64 host that can run the published CLI.

   ```yaml
   name: Read Strato projects
   on:
     push:
       branches: [main]
   permissions:
     contents: read
     id-token: write
   jobs:
     read:
       runs-on: ubuntu-latest
       steps:
         - name: Install Strato CLI
           run: |
             base=https://github.com/samcat116/strato/releases/latest/download
             curl -fsSLO "$base/strato-cli-linux-x86_64.tar.gz"
             curl -fsSLO "$base/strato-cli-linux-x86_64.tar.gz.sha256"
             sha256sum -c strato-cli-linux-x86_64.tar.gz.sha256
             tar xzf strato-cli-linux-x86_64.tar.gz
             sudo install strato /usr/local/bin/strato
         - name: Read projects
           env:
             STRATO_SERVER: ${{ vars.STRATO_SERVER }}
             SERVICE_ACCOUNT: ${{ vars.STRATO_SERVICE_ACCOUNT }}
           run: |
             strato login --server "$STRATO_SERVER" \
               --service-account "$SERVICE_ACCOUNT" --oidc-audience "$STRATO_SERVER"
             strato api /api/projects
             strato logout
   ```

   `id-token: write` lets this job request a GitHub ID token; it does not grant
   other repository write access. The CLI requests that token for the audience
   you pass, exchanges it, and keeps only the short-lived Strato credential.
   If you set a different audience in the trust, pass that exact value to
   `--oidc-audience`. An environment trust instead uses
   `repo:OWNER@123/REPO@456:environment:production`; configure a protected
   GitHub environment named `production` and set `environment: production` on
   the job. [GitHub's OIDC reference](https://docs.github.com/en/actions/reference/security/oidc)
   describes the subject and claims for each context.

## GitLab CI

Create and protect a GitLab `main` branch. Find the project's numeric ID on
its project overview. The default [GitLab ID token](https://docs.gitlab.com/ci/secrets/id_token_authentication/)
has subject `project_path:GROUP/PROJECT:ref_type:branch:ref:main` and a
`project_id` claim. If your project customizes its subject, use that exact
subject instead. Create a separate service account and policy as above, then add
this trust. Use your GitLab instance's HTTPS origin for `issuer` (the example
uses GitLab.com); allow self-managed hosts as described below.

```json
{
  "name": "gitlab-main",
  "issuer": "https://gitlab.com",
  "subject": "project_path:GROUP/PROJECT:ref_type:branch:ref:main",
  "claims": { "project_id": "789" }
}
```

Save it as `gitlab-trust.json` and run
`strato service-account add-oidc-trust "$SERVICE_ACCOUNT" --file gitlab-trust.json`.
Set `STRATO_SERVER` and `STRATO_SERVICE_ACCOUNT` as GitLab CI/CD variables,
then commit this `.gitlab-ci.yml` on the protected branch:

```yaml
stages: [read]
read-strato:
  stage: read
  image: ubuntu:24.04
  rules:
    - if: '$CI_COMMIT_BRANCH == "main" && $CI_COMMIT_REF_PROTECTED == "true"'
  id_tokens:
    STRATO_OIDC_TOKEN:
      aud: https://strato.example.com
  script:
    - apt-get update && apt-get install -y ca-certificates curl
    - base=https://github.com/samcat116/strato/releases/latest/download
    - curl -fsSLO "$base/strato-cli-linux-x86_64.tar.gz"
    - curl -fsSLO "$base/strato-cli-linux-x86_64.tar.gz.sha256"
    - sha256sum -c strato-cli-linux-x86_64.tar.gz.sha256
    - tar xzf strato-cli-linux-x86_64.tar.gz
    - install strato /usr/local/bin/strato
    - strato login --server "$STRATO_SERVER" --service-account "$STRATO_SERVICE_ACCOUNT" --oidc-token-env STRATO_OIDC_TOKEN
    - strato api /api/projects
    - strato logout
```

GitLab creates `STRATO_OIDC_TOKEN` for this job with the stated audience.
For an environment, add an `environment:` to the job and require its exact
`environment` claim in the trust. See [GitLab's ID token documentation](https://docs.gitlab.com/ci/secrets/id_token_authentication/)
for its token fields.

## Another OIDC issuer

The issuer must publish HTTPS OIDC discovery and signing keys and issue signed
JWTs with `iss`, `sub`, `aud`, `iat`, `nbf`, and `exp`. Ask the operator to allow
its host. Create a service account with only the needed access, then add an
exact trust for its issuer, audience, subject, and any stable string claims:

```json
{
  "name": "build-main",
  "issuer": "https://ci.example.net",
  "audience": "https://strato.example.com",
  "subject": "project:123:branch:main",
  "claims": { "project_id": "123" }
}
```

Sign in with `strato login --server "$STRATO_SERVER" --service-account
"$SERVICE_ACCOUNT" --oidc-token-file "$OIDC_TOKEN_FILE"`, or use
`--oidc-token-env NAME`. Supply a fresh outside token at sign-in and when the
one-hour Strato token needs renewal. The CLI rereads the file or variable;
it does not store the outside token.

## Operator and revocation notes

The default discovery host list includes GitHub Actions and GitLab.com.
`OIDC_DISCOVERY_ALLOWED_HOSTS` **replaces** that built-in list when set. If you
set it, include every issuer host still in use, for example
`token.actions.githubusercontent.com,gitlab.com,ci.example.net`. The separate
`OIDC_DISCOVERY_ALLOWED_SUFFIXES` setting also replaces its default suffix
list. Only allow hosts you trust: the control plane fetches discovery and keys
from them through its guarded HTTP client. A self-managed GitLab instance must
have an HTTPS discovery endpoint reachable by the control plane.

List a trust with `strato service-account oidc-trusts "$SERVICE_ACCOUNT"`.
Remove it with `strato service-account remove-oidc-trust "$SERVICE_ACCOUNT"
"$TRUST_ID"`. Removal immediately invalidates Strato tokens issued through
that trust, even before their one-hour expiry. The next exchange of the same
outside token is refused. To narrow or change a trust, delete it and add a new
one; review dependent jobs first.
