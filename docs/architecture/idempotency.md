# Mutation idempotency

A client can send an `Idempotency-Key` header on a supported mutation so that a
retry returns the first committed outcome instead of repeating the work. This
page lists the supported routes and the rules for adding one.

## Behavior

- A key is scoped to the acting principal and expires after 24 hours.
- A key binds the method, the path (including query) and the canonical JSON
  body. Reusing it for a different request returns 422.
- A replay reauthorizes the caller against the resource before answering.
- A concurrent duplicate waits for the winner and replays its outcome; if the
  winner has not committed, it returns 409.
- An empty key, or one longer than 255 characters, returns 400.
- Requests without the header, and non-mutation methods, are unaffected.

Authentication, credential-restriction and user-security middleware run before
the idempotency check. Supported handlers reserve and complete the claim inside
the transaction that performs the mutation.

For `POST /api/vms` and `DELETE /api/vms/{id}`, generate a key before
sending the first request. If the connection breaks or the response is
ambiguous, repeat the same request with the same credentials and key within
24 hours. The VM detail, mutation ID and target generation in the 202 body
describe the original acceptance. Use `GET /api/operations/{id}` with the
mutation ID for progress. A new key expresses a new intent.

These two handlers encode their response before commit, even for unkeyed
calls. A failed detail lookup rolls back the mutation. Only keyed requests
retain a replayable copy. Replay checks current read access while the VM
exists and uses the principal's stored response after removal. Older claims
without a stored response still need a live VM to reconstruct the detail.

A route opts in with `.supportsIdempotency()` at registration. Every other
POST, PUT, PATCH and DELETE route rejects the header before principal lookup,
replay lookup or handler execution:

```http
HTTP/1.1 400 Bad Request
Content-Type: application/json

{"error":true,"reason":"Idempotency-Key is not supported for this route"}
```

## Supported routes

These 39 operations are the ones that carry the OpenAPI `IdempotencyKey`
parameter.

| Method | Route | Claim path |
| --- | --- | --- |
| POST | `/api/vms` | VM creation workflow |
| PUT | `/api/vms/{vmID}` | Controller reservation / ResourceMutation |
| PUT | `/api/vms/{vmID}/guest-config` | VMGuestConfigMutation transaction (including unchanged configurations) |
| DELETE | `/api/vms/{vmID}` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/start` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/retry-placement` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/interfaces` | ResourceMutation.accept |
| DELETE | `/api/vms/{vmID}/interfaces/{interfaceID}` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/interfaces/{interfaceID}/retry` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/stop` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/restart` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/pause` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/resume` | ResourceMutation.accept |
| POST | `/api/vms/{vmID}/actions/run` | Controller reservation, before the command limits |
| POST | `/api/vms/{vmID}/snapshots` | Snapshot capture transaction |
| DELETE | `/api/vms/{vmID}/snapshots/{snapshotID}` | SnapshotArtifactMutation → ResourceMutation |
| POST | `/api/vms/{vmID}/snapshots/{snapshotID}/restore` | ResourceMutation.accept |
| POST | `/api/sandboxes` | Sandbox creation workflow |
| DELETE | `/api/sandboxes/{sandboxID}` | ResourceMutation.accept |
| POST | `/api/sandboxes/{sandboxID}/start` | ResourceMutation.accept |
| POST | `/api/sandboxes/{sandboxID}/stop` | ResourceMutation.accept |
| POST | `/api/sandboxes/{sandboxID}/restart` | ResourceMutation.accept |
| POST | `/api/sandboxes/{sandboxID}/snapshots` | Snapshot capture transaction |
| DELETE | `/api/sandboxes/{sandboxID}/snapshots/{snapshotID}` | SnapshotArtifactMutation → ResourceMutation |
| POST | `/api/sandboxes/{sandboxID}/snapshots/{snapshotID}/restore` | ResourceMutation.accept |
| POST | `/api/sandboxes/{sandboxID}/snapshots/{snapshotID}/fork` | sandbox creation, one claim for the whole batch |
| POST | `/api/sandboxes/{sandboxID}/snapshots/{snapshotID}/export` | SnapshotArtifactMutation → ResourceMutation |
| POST | `/api/volumes` | Controller reservation / ResourceMutation |
| DELETE | `/api/volumes/{volumeId}` | ResourceMutation.accept |
| POST | `/api/volumes/{volumeId}/attach` | ResourceMutation.accept |
| POST | `/api/volumes/{volumeId}/detach` | ResourceMutation.accept |
| POST | `/api/volumes/{volumeId}/resize` | ResourceMutation.accept |
| POST | `/api/volumes/{volumeId}/io-limits` | ResourceMutation.accept |
| POST | `/api/volumes/{volumeId}/snapshot` | Snapshot capture transaction |
| POST | `/api/volumes/{volumeId}/clone` | Controller reservation / ResourceMutation |
| DELETE | `/api/volumes/{volumeId}/snapshots/{snapshotId}` | SnapshotArtifactMutation → ResourceMutation |
| POST | `/api/volumes/{volumeId}/snapshots/{snapshotId}/restore` | ResourceMutation.accept |
| POST | `/api/volumes/{volumeId}/snapshots/{snapshotId}/export` | SnapshotArtifactMutation → ResourceMutation |
| POST | `/api/floating-ips` | Controller reservation, before the address is chosen |

A replayed command answers with the command's current state, output included. The
claim itself never holds output, so output is gone once its own record is.

## Requests without a key

A double-click, a client retry or a replayed webhook usually carries no key. Two
identical requests that arrive at once, on one replica or on two, must leave the
same rows as the same two requests in a row:

- The second create of something with a unique name returns 409. An unhandled
  unique or foreign key violation becomes a 409 too, never a 500
  (`DatabaseTransientErrorMiddleware`).
- The second delete returns 404, or repeats the 202 of an asynchronous delete.
- Setting something to a value it already has succeeds again.
- Some requests are valid twice, such as creating two VMs or running a command
  again. Only a key makes a retry of those safe.

A check and the write that depends on it belong in one transaction. Lock the row
first with `lockRow(_:on:)`, or the advisory lock that its other writers take, and
read again after that. `keepRow(_:on:)` keeps a row that a new one refers to
without a foreign key. When something and its parent both need a lock, take the
parent's first.

The same holds for background work: a sweep lock saves effort but is not a
guarantee, because it is skipped while Valkey is down. A sweep has to claim each
row that it acts on.

`DoubleFireTests` sends every write route twice, runs the background jobs and
the agents' messages on two replicas, and lets pairs such as a delete and an attach collide.
It lists the routes itself, so a new write route fails the test until
`DoubleFireRoutes.swift` has a request for it. If repeating the request adds
something on purpose, `repeating` there says why. To run a few cases:

```bash
DOUBLE_FIRE_ONLY='floating-ips' swift test --package-path control-plane --filter DoubleFire
```

Set `DOUBLE_FIRE_REPORT=1` as well to print the replies and changed tables of each case.

## Unsupported routes

Every other mutation route is unsupported, with no exemptions. That includes
network mutations, VM metadata PATCH, sandbox and volume metadata PUT, VM fleet
runs, VM and sandbox exec, console, session and API-key minting, identity and IAM mutations, generated project handlers, SCIM,
SSF, agent control and artifact uploads.

- Sandbox exec stays unsupported although its suspended-wake branch uses
  `ResourceMutation`: its running branch mints a session without a claim.
- An update or artifact upload that is naturally repeatable is not a replay
  guarantee.
- `GET /agent/update/v1` is a read, so it ignores the header.

## Adding a supported route

1. Audit every successful branch of the handler and all of its side effects.
2. Change the route declaration, the table above and `openapi.yaml` together.

`IdempotencyRouteTests` compares the registered declarations with the OpenAPI
parameters and with the table on this page, and drives every unmarked mutation
through the guard with a side-effect sentinel, so a new unmarked route is
rejected and covered automatically. `IdempotencyTests` covers principal
scoping, concurrent claims and replay.

## CLI

The CLI generates a key only for the supported OpenAPI operation IDs.
Unsupported calls, including both exec and wake attempts, are sent without the
header unless the caller supplies a key, which the server then accepts or
rejects. The key is added outside the authentication middleware, so a retry
after a token refresh carries the same key and body.
