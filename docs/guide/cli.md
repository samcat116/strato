# Working with the Strato CLI

[Install the CLI and sign in](./getting-started.md#install-the-cli). Use `strato --help` to find a command family and `strato vm create --help` to see its arguments. These examples use shell variables for IDs. Supply the IDs for your deployment.

## Sign in from CI as a service account

For a complete setup from a new repository, including issuer host settings and
GitHub Actions and GitLab CI workflows, see [CI sign-in with OIDC](./ci-oidc.md).

Give the service account an [outside OIDC trust](../architecture/iam.md#outside-oidc-issuers-for-service-accounts) and the roles its job needs. In GitHub Actions, grant the job `permissions: id-token: write`, then sign in without a browser:

```bash
strato login --server https://strato.example.com --service-account "$SERVICE_ACCOUNT" \
  --oidc-audience https://strato.example.com
strato api /api/projects
```

The CLI asks the runner for a fresh outside token, exchanges it for a one-hour Strato token, and binds that token to this login's key. Later commands renew it by asking the runner again. The outside token is never stored in the CLI config. If the trust uses a different audience, pass that value with `--oidc-audience`.

Outside GitHub Actions, use `--oidc-token-file PATH` or `--oidc-token-env NAME` with `--service-account`. The CLI rereads that source when renewal is needed. The file or environment variable must contain a fresh token at that time. `strato logout` revokes the current Strato token on the server.

Manage a service account's outside identities with `strato service-account oidc-trusts "$SERVICE_ACCOUNT"`, `add-oidc-trust "$SERVICE_ACCOUNT" --file trust.json`, and `remove-oidc-trust "$SERVICE_ACCOUNT" "$TRUST_ID"`. The JSON file uses the API's `name`, `issuer`, `subject`, optional `audience`, and optional `claims` fields. For example, a GitHub Actions trust for one repository branch is:

```json
{
  "name": "release-main",
  "issuer": "https://token.actions.githubusercontent.com",
  "subject": "repo:owner@123/repo@456:ref:refs/heads/main",
  "claims": { "repository_owner_id": "123", "repository_id": "456" }
}
```

Use the numeric IDs from your repository. Removing a trust immediately revokes Strato tokens issued through it.

| Programmatic credential | How to use it | Acts as |
|---|---|---|
| Browser-approved login (`st_`, `rt_`) | `strato login` | The approving user |
| Outside OIDC exchange (`sat_`) | `strato login --service-account` | One service account; ends when its trust is removed |
| API key (`sk_`) | Direct API calls, as the bearer token. The CLI doesn't take one | The key's creating user |
| JWT-SVID | Direct API calls, as the bearer token | A registered workload or service account |

The CLI keeps its contexts and logins in `$XDG_CONFIG_HOME/strato`, or in `$HOME/.config/strato` without that variable. Give each job its own `HOME` or `XDG_CONFIG_HOME` to keep their logins apart.

## Find resources and follow changes

```bash
strato org list
strato project list
strato site list --org "$ORG"
strato network list --project "$PROJECT"
strato image list --project "$PROJECT"
strato volume pools --project "$PROJECT"
```

Inventory commands with `--limit` and `--offset` read the whole matching inventory by default. The limit caps the total returned. Lists reflect live data. If the total changes between offset pages or the same resource ID appears twice, the CLI stops before printing a partial inventory. Rerun the query after the changes settle. Use `-o json` to get one array for scripts. Log streams instead print one JSON object per line. Recent operation history has its own limit of 100 entries.

VM and sandbox create commands wait by default. To continue immediately, use `--no-wait`. Save both IDs from the receipt. The resource ID names the new object and the operation ID tracks that particular change, including failures.

```bash
strato vm create worker --image "$IMAGE" --project "$PROJECT" --network "$NETWORK" \
  --pool "$POOL" --cpu 2 --max-cpu 4 --no-wait -o json
strato operation wait "$OPERATION" --timeout 300
strato vm status "$VM"
strato vm operations "$VM" --limit 10
strato operation get "$OPERATION"
```

An accepted change can outlive a connection failure. If tracking fails, use the IDs printed on stderr with `strato operation get` or `strato operation wait`. Resubmitting the change can create a second operation. An explicit wait prints the terminal result, including any captured command output, and exits nonzero on failure.

A timeout stops the client from waiting. The server can still finish the operation. If a timeout interrupts a token refresh and the next command cannot authenticate, run `strato login` again. For a move between hosts, check `strato vm migrations "$VM"` instead. To choose Ceph storage for migration or to work with disk images and snapshots, see [Storage from the CLI](./cli-storage.md).

## Label and annotate resources

Labels are for access decisions, so changing them takes the `label:manage` permission on top of the right to update the resource. Annotations are free-form notes that never decide access. Neither is inherited: a project's labels say nothing about the VMs in it.

Every kind of resource has a `labels` command. Without options it shows both, and it changes only the keys you name.

```bash
strato vm labels "$VM"
strato vm labels "$VM" --label team=web --remove-label tier --annotation owner=kim
strato volume snapshot labels "$VOLUME" "$SNAPSHOT" --remove-annotation note
strato vm create worker --image "$IMAGE" --project "$PROJECT" --network "$NETWORK" --label team=web
```

A copy starts with the labels and annotations of its source. Commands that create from a JSON file take `labels` and `annotations` as objects in that file.

Lists take `--filter` with `label:KEY=VALUE`, `label:KEY` for any value, or `!label:KEY` for what lacks the key, and the same with `annotation:`. Repeat it to combine filters. Combined with `labels`, that labels everything a list finds.

```bash
strato vm list --filter label:team=web --filter '!annotation:owner'
strato volume list --project "$PROJECT" --filter '!label:team' -o json | jq -r '.[].id' |
  while read -r id; do strato volume labels "$id" --label team=web; done
```

## Configure a VM

Select exactly one of `--network`, `--network-name` or `--network-interfaces` when creating a VM. Use a JSON array for multiple interfaces, in slot order. For example, save this as `interfaces.json` in a project that has networks named `frontend` and `backend`.

```json
[
  {"networkName": "frontend"},
  {"networkName": "backend", "mtu": 1400}
]
```

```bash
strato vm create api --cpu 2 --max-cpu 4 --image "$IMAGE" --project "$PROJECT" \
  --network-interfaces interfaces.json --user-data-file cloud-init.yaml
strato vm interfaces list "$VM"
strato vm update "$VM" --cpu 3 --description "API worker"
strato vm logs "$VM" --since 30m --tail 50
strato vm sessions list "$VM"
```

The interface file accepts one to eight interfaces and up to 64 KiB. The field for security groups is `securityGroupIds`. An unknown field stops the request and identifies the interface by its zero-based index. For x86 QEMU guests, pair `--no-metadata` with `--metadata-source iso` so bootstrapping can use the config drive.

VM logs can include agent lifecycle events alongside guest console output. Use `strato vm update "$VM" --clear-balloon-target` to release a memory balloon target. Leave both balloon options out to keep it unchanged.

An immediate VM update returns the VM. A live resize that starts an operation waits for completion by default. Use `--no-wait` to get the receipt immediately. The server checks whether the VM supports a requested resize. If placement failed, inspect the status and resolve the cause before running `strato vm retry-placement "$VM"`.

Use `strato vm metadata "$VM" --file metadata.json` to replace the supplied fields. For example, `{"annotations":{"role":"web"}}` replaces all annotations and leaves SSH keys unchanged. An empty annotations object clears them. An empty `sshAuthorizedKeys` array clears the authorized keys.

## Run a networked sandbox

```bash
strato sandbox create job --image "$OCI_IMAGE" --project "$PROJECT" \
  --network "$NETWORK" --security-group "$GROUP" --env MODE=check \
  --workdir /work --entrypoint /bin/sh --start -- -c 'echo "$MODE"'
strato sandbox status "$SANDBOX"
strato sandbox operations "$SANDBOX"
strato sandbox update "$SANDBOX" --ttl 1800
strato sandbox logs "$SANDBOX" --follow --timestamps
strato sandbox logs "$SANDBOX" --source exec --session "$SESSION" -o json
```

A new sandbox has no network interface unless you name a network. Repeat `--security-group`, `--entrypoint` or `--env` for multiple values. Arguments after `--` replace the image command. The TTL is an idle budget in seconds. Reading logs counts as activity. Exec logs require `sandbox:exec` and exclude terminal sessions.

If an entire page has the same timestamp and the CLI cannot continue within it, the follower warns on stderr. The API cannot distinguish further entries at that exact timestamp.

### Restore or export a sandbox snapshot

```bash
strato sandbox snapshot list "$SANDBOX"
strato sandbox snapshot export "$SANDBOX" "$SNAPSHOT"
strato sandbox snapshot download "$SANDBOX" "$SNAPSHOT" config --file config.img
```

Download requires export permission, a completed export and a new destination file. Artifact kinds are `config`, `memory`, `vmstate` and `rootfs`. Protect these files as guest data. The agent performs the upload during export. Check the export state and any error with `strato sandbox snapshot list`. A temporary hold can still block download after export. Wait for the hold to expire before retrying. The config drive is a binary image.

`strato sandbox snapshot restore "$SANDBOX" "$SNAPSHOT"` rewinds the original sandbox **in place**, replacing its current state. Use `strato sandbox fork "$SANDBOX" "$SNAPSHOT"` to create a separate sandbox.

## Administer resources

Commands that accept a JSON request file name the request schema in `--help`. Use the exact field names in the [API reference](../api-reference.md). The CLI checks the document against the generated request type before sending it. The server still validates permissions, field combinations and resource state.

For example, set `PROJECT` to a project UUID and create a security group.

```bash
printf '{"name":"web","projectId":"%s"}\n' "$PROJECT" > group.json
strato security-group create --file group.json
strato security-group list --project "$PROJECT"
```

## Give access with policies

A policy says what is allowed or blocked, for whom, where and until when. Name people, machines and places by type and name:

```bash
strato policy create billing-viewers --allow viewer --allow vm:restart \
  --who vm/web-1 --who group/payments --where project/billing
strato policy create bob-on-web-1 --allow vm:editor \
  --who user/bob@example.com --where vm/web-1 --until 30d
strato policy create no-deletes --block vm:delete --who everyone \
  --except group/platform --where folder/production --dry-run
```

`--dry-run` says who gains or loses what, and saves nothing. When a name fits more than one thing, put its project or folder in front, such as `vm/billing/web-1`, or use the ID. `--until` takes a length (`12h`, `30d`, `2w`), a day, which still counts in full, or an ISO 8601 time.

`strato policy update` changes only what you pass. A list you pass replaces the whole list. It refuses if someone else changed the policy since it was read.

To give several machines the same access, put them in a group and name the group in the policy:

```bash
strato group machines-add "$ORG" "$GROUP" vm/billing/web-1 sandbox/ci-runner service-account/deployer
strato group machine-remove "$ORG" "$GROUP" sandbox/ci-runner
```

### Match on labels

`label/KEY=VALUE` names everyone and everything in the groups that carry a label. `label/KEY` takes any value. `--label` narrows the places to what has the label, and `--same-label` to what has the caller's own value for the key:

```bash
strato policy create teams --allow vm:operator \
  --who label/team --where project/billing --same-label team
strato policy create no-changes-in-restricted --block 'vm:*' --who everyone \
  --except group/platform --where folder/production --label class=restricted --unlabeled allow
```

A block with a label needs `--unlabeled block` or `--unlabeled allow`, which decides about resources that have no such label. A policy that allows with a label can't allow creating.

### Find access that nobody uses

```bash
strato policy list --unused 90d
strato policy get billing-viewers
```

The list has the policies that allowed or blocked nothing for that long. A policy that is newer isn't listed, and says "not enough history yet". `get` names the permissions in it that nobody used for 90 days, and what it would be without them. The policy's page has a button that puts those in the form.

Nothing is removed by itself. Before you do it, think of access that is only for emergencies, and of a block that nobody has run into yet.

### Keep policies in Git

A folder holds one YAML file for each policy. The web interface shows the same text under "File".

```yaml
# policies/billing-viewers.yaml
name: billing-viewers
allow:
  - viewer
  - vm:restart
who:
  - vm: billing/web-1
  - group: payments
where:
  - project: billing
until: 2027-01-31
```

```bash
strato policy export policies          # write the policies you have as files
strato policy plan policies            # show what applying the folder would change
strato policy apply policies           # ask, then make all of the changes or none
```

A plan lists each policy that changes, and who gains or loses which permissions. It exits with 0 when nothing would change, 2 when something would, and 1 when the files can't be applied, so a pipeline can tell them apart. In a pipeline, pass the fingerprint of the plan that was reviewed: `strato policy apply policies --expect FINGERPRINT` refuses if the plan changed since. `--yes` applies whatever the plan is now. A policy that blocks and reads labels in `when` or narrows a place by them also locks those labels there, which the plan shows as `locked labels`.

Removing a file removes its policy with the next apply. Policies that weren't made from these files are left alone. The folder's name says which policies belong together, so give two repositories different names with `--set`.

A policy from files can't be changed in the web interface or with `strato policy update`. To change that, run `strato policy detach NAME` and remove its file.

A file says labels like this:

```yaml
name: teams
allow:
  - vm:operator
who:
  - label: team
where:
  - project: billing
    same-label: team
    label: class=internal
```

`label` and `same-label` also take a list. A place can be there twice with different labels. A block with a label also needs `unlabeled: block` or `unlabeled: allow`. A block with `same-label: team` keeps people out of what has their own team. To give each team only its own resources, use an allow with it.

In a file, a day in `until` counts in full in UTC, so that it means the same on every computer.

## Call any API path

`strato api` sends a request to any path of the [API](../api-reference.md) with your login. Use it in scripts, and for anything that has no command of its own.

```bash
strato api /api/projects
strato api "/api/vms?limit=5" | jq -r '.items[].name'
strato api /api/vms -d @vm.json
strato api -X PUT "/api/vms/$VM" -d '{"cpu":2}'
strato api "/api/projects/$PROJECT/images/$IMAGE/artifacts" -F kind=disk-image -F file=@disk.qcow2
strato api "/api/projects/$PROJECT/images/$IMAGE/download?artifact=disk-image" --file disk.qcow2
```

The path starts with a slash, and the server always comes from the context, so there is no `--server` option. The method is GET, or POST with a body. A body from `-d` is JSON unless `-H 'Content-Type: …'` says otherwise. `@file` reads a file and `@-` reads standard input.

The response body goes to standard output, or to `--file`, exactly as the server sent it. A status outside 200 to 299 also prints the reason on standard error and exits nonzero. For scripts that expect such a status, `--status` with `--file` prints only the code and exits 0 whenever the server answered. If the server refuses your login and it can't be renewed, the status is 401. `--include` prints the status and headers before the body.

```bash
code=$(strato api "/api/vms/$VM" -X PUT -d '{"cpu":1}' --status --file answer.json)
```

The command doesn't follow redirects, and it never prints your token. Several commands can run at once: they share one login, and only one of them refreshes it. For a script that should do less than you can, make a limited login in its own context:

```bash
strato login --context ci-images --server https://strato.example.com \
  --actions 'image:*' --node-type project --node-id "$PROJECT"
strato api "/api/projects/$PROJECT/images" --context ci-images
```

## Find and change settings

Use the following commands to find the relevant scope and inspect existing settings before a change.

| Task | Examples |
| --- | --- |
| Network access | `strato network acl "$NETWORK"`, `strato floating-ip pools`, `strato load-balancer list --project "$PROJECT"` |
| Object storage | `strato object-storage list --project "$PROJECT"`, `strato bucket list --project "$PROJECT"`, `strato bucket key list --site "$SITE" --project "$PROJECT"`, `strato vm buckets grant "$VM" "$BUCKET"` |
| Tenant resources | `strato org projects "$ORG"`, `strato folder list "$ORG"`, `strato group list "$ORG"`, `strato group machines "$ORG" "$GROUP"`, `strato org members "$ORG"` |
| Quotas | `strato quota project-list "$PROJECT"`, `strato quota usage "$QUOTA"` |
| Access | `strato policy list --where project/billing --inherited`, `strato policy list --who user/bob@example.com`, `strato policy list --unused 90d`, `strato iam actions` |
| Identities and events | `strato service-account list "$PROJECT"`, `strato audit org "$ORG" --limit 20`, `strato webhook list "$ORG"` |
| Infrastructure | `strato agent enrollments`, `strato site uplink "$SITE"`, `strato storage-device list --site "$SITE"`, `strato ceph get "$SITE"` |

`strato org switch` changes the current organization on the server. Use `strato context set` to change local defaults. To invite someone with access to the whole organization, add `"access":"viewer"` (or `operator`, `editor` or `admin`) to the file for `strato org member-add`. Give all other access with `strato policy`. To move a folder to the top level, use `{"newParentOuId":null}`.

`site update` requires `--replace` because it replaces descriptive fields and the network controller. Omitted values for those settings are cleared. Omitted labels and annotations are kept; an empty object clears them. To change only burstable settings, use [resource class configuration](./getting-started.md#edit-a-resource-class).

`strato agent drain "$AGENT"` moves the running VMs off a host before work that interrupts them. It shows first what has to stay, and asks; `--yes` skips the question. See [emptying a host](../deployment/agents.md#emptying-a-host).

When an agent removal or offline request reports `disconnectConfirmed: false`, the server saved the change but could not confirm the socket closed. Check agent state before taking further action.

For `site uplink-update` and `site addresses-update`, include both address families in the request file. Use `--clear-ipv6` with an IPv4-only file to remove IPv6, or `--clear` alone to remove both. For `floating-ip pool-update`, include the gateway or explicitly pass `--clear-gateway`. See [networking](../architecture/networking.md) for replacement examples.

Project-wide quotas accept `maxLoadBalancers`. Omit this field and `maxNetworks` for environment-specific quotas.

Audit commands cap the end of the query at the client’s start time so events recorded by the search stay outside subsequent pages. Use `strato iam decisions --before` with an ISO 8601 timestamp for a strict time bound. For the next page, pass the last decision’s ID to `--before-id` instead. This keeps entries with identical timestamps and requires a control plane that supports the ID cursor.


## Retire a TCP backend during a rolling replacement

Use cooperative retirement when the application can close its listening
socket and keep serving accepted connections. Start the replacement and
confirm it is online. Stop accepting connections on the old backend first.
Leave the old process and its VM running, then run

```sh
strato load-balancer backend-retire "$LB" "$BACKEND" --grace-seconds 30 --timeout 120
```

This requires OVN health checks, a VM backend, a healthy VM peer and one
shared TCP backend port. During the interval the backend stays configured
so OVN can retain the reply path. New requests can still fail until health
checks detect the closed listener and forwarding rules converge.

The grace (1–3600 seconds) measures observed offline time, including time
already offline. It takes at least two reports. A recovery, missing verdict,
controller handoff, or stale gap restarts the interval. Any configuration generation change
stops this command. A timeout stops polling without scheduling a deletion.
Check membership after an interrupted request because the last attempt may
have committed. On older servers the command fails without falling back to
immediate deletion.

Choose a grace long enough for outstanding requests. Strato does not count
active connections or force TCP resets. Connections still open when membership
is removed may stall. Ordinary `backend-delete` still removes immediately.
