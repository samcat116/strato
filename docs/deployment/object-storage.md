# Object Storage

Strato can use a Ceph Object Gateway (RGW) that you already run as the S3 service of a site. You
register it once, and one of the site's agents looks after it from then on.

Projects then reserve space on it, which counts against their quota, and make buckets and access keys in it.

In the web UI, a site administrator registers the gateway under **Infrastructure > Sites**, in the
site's menu at **S3 gateway**. Projects find everything else under **Storage > Buckets**. This page
shows the API, which the `strato` CLI covers too.

## Requirements

- Ceph 19.2 (Squid) or later. Earlier releases have no accounts, which keep projects apart.
- The site's agents can reach the gateway over HTTP or HTTPS. They need no Ceph software.
- The control plane has `STRATO_SECRET_ENCRYPTION_KEY`, because it stores the administrator's key.
- The clocks of the gateway and the agents agree. S3 refuses requests that are 15 minutes off.

Use HTTPS. Over plain HTTP, anyone on the way can read objects.

## Prepare the gateway

Create a user for Strato, and keep the `access_key` and `secret_key` that it prints:

```bash
radosgw-admin user create --uid=strato-admin --display-name=Strato \
  --caps="accounts=*;buckets=read;info=read;users=*"
```

This user can manage every account and bucket of the gateway, so give the key to nobody else.

The agent that looks after the gateway gets the key, and any other agent of the site may have to take
over. Whoever controls one of these hosts can therefore control the gateway. If that is too much for
what else is stored there, run a separate gateway and cluster for Strato.

The gateway must know the host name that clients use, or it takes the name for that of a bucket:

```bash
ceph config set client.rgw rgw_dns_name s3.example.com
ceph orch restart rgw.<service>
```

If the zone group lists `hostnames`, add the name there instead.

## Register it

You need to be able to manage the site.

```bash
curl -X PUT "$STRATO/api/sites/$SITE/object-storage" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{
    "endpoint": "https://s3.example.com",
    "accessKey": "<access_key>",
    "secretKey": "<secret_key>"
  }'
```

| Field | Meaning |
| --- | --- |
| `endpoint` | The URL that S3 clients use |
| `adminEndpoint` | Where agents reach the gateway's admin API, if that is another address |
| `caCertificates` | PEM certificates to trust for both, if a private CA signed the gateway's |
| `accessKey`, `secretKey` | The user from above. The secret key is encrypted at rest and never shown again |

The same request changes the settings later. Without `secretKey`, the stored one stays.

With the CLI: `strato object-storage gateway set` and `gateway get`.

## Check that it works

`GET /api/sites/{id}/object-storage` shows `health`:

- `ok`: an agent can manage the gateway. `release` names its Ceph release.
- `error`: `lastError` says what is wrong, such as a missing capability, an old release or a
  certificate that isn't trusted. The agent looks again every minute.
- `unknown`: no agent has looked at these settings yet, or not for 15 minutes.
  `managingAgentIssue` says whether that is because no agent can.

If the managing agent goes offline, another one of the site takes over after five minutes. That is also
so if you force it offline or remove it, because it may still be working on the gateway.

## Reserve space for a project

This needs the action `objectstorage:reserve` on the project, which the editor role has.

```bash
curl -X PUT "$STRATO/api/projects/$PROJECT/object-storage/$SITE" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{"reservedGB": 100}'
```

The project gets an account on the gateway that can hold that much. `status` in the answer, and in
`GET` on the same path, is `ready` once the gateway has it. If it is `error`, `lastError` says why,
and the agent tries again every minute. The same request with another size changes the reservation.
A size below what the project stores is refused. Strato measures that every five minutes, so after you
delete objects it takes a moment until you can make the reservation smaller.

All reserved space counts against the project's quotas, used or not. A quota limits it with
`maxObjectStorageGB`; without that there is no limit. After you make a reservation smaller, the old size
counts until the gateway holds the project to the new one. An environment's quota can't limit it, because
the space belongs to the whole project.

`DELETE` on the path gives the space up. The entry disappears, and its quota is free again, once the
gateway has deleted the account. It is refused while there are buckets. A project can't be deleted, or
moved to another organization, while it has object storage. Within the organization
it takes its space along, if the site serves the new place and the quotas there allow it.

With the CLI: `strato object-storage reserve`, `get`, `list` and `release`.

### See how much is in use

Every five minutes, the agent asks the gateway how much is stored. The project's page in the web UI
shows that next to the reserved size, and the bucket list has the size of each bucket. In the API it is
`usage`, with the time in `measuredAt`. Old versions and unfinished uploads count, and each object is
rounded up to 4 KiB, as for the gateway's limit. `isNearlyFull` is on from 80 percent of the reserved
size, and the web UI then shows a warning. Quotas keep counting the reserved size.

Requests and traffic of the last 24 hours are shown for each project as well, if the gateway keeps a
usage log and Strato's user may read it:

```bash
ceph config set client.rgw rgw_enable_usage_log true
ceph orch restart rgw.<service>
radosgw-admin caps add --uid=strato-admin --caps="usage=read"
```

They cover requests for objects and lists of them. The log grows, so delete old entries from time to
time with `radosgw-admin usage trim`.

If Strato knows the gateway's Ceph cluster, because it runs it or because it is
[registered](./ceph.md), it makes no new buckets and reserves no more space while that cluster is
85 percent full or a disk is nearly full. Existing buckets keep working.

## Buckets

A project makes buckets in the space it reserved. This needs `bucket:create`, which the editor role
has.

```bash
curl -X POST "$STRATO/api/buckets" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{
    "name": "assets", "projectId": "'$PROJECT'", "siteId": "'$SITE'"
  }'
```

A name has 3 to 63 lowercase letters, digits and hyphens. It is unique within the organization on
that gateway, so another organization can use the same one. `status` is `ready` once the gateway has
the bucket, and later once it has a change.

| Field | Meaning |
| --- | --- |
| `versioning` | Keep the earlier versions of objects that are overwritten or deleted |
| `objectLock` | Let clients protect versions from deletion for a time. Only at creation, and it keeps versioning on |
| `publicRead` | Let anyone read objects whose name they know. Listing them stays private |
| `expirationDays` | Delete objects this many days after they were written |
| `noncurrentExpirationDays` | Delete earlier versions this many days after they were replaced |

`PUT /api/buckets/{id}` changes all but `objectLock`. `0` turns an expiration off. Turning
`publicRead` on takes `bucket:publish`, which only administrators have. `publicUrl` in the answer is
then where objects are, followed by their name.

Strato sets a bucket's access policy, versioning and lifecycle rules, and puts them back if they
differ. Don't change them with S3 tools.

`DELETE /api/buckets/{id}` deletes an empty bucket. If it still holds objects, it stays, and
`deletionError` says so. `POST /api/buckets/{id}/empty` deletes everything in it for good, including
earlier versions and unfinished uploads. `isEmptying` tells whether that is still going on. Until it
is false, what you upload may be deleted as well. Versions that object lock protects are kept, and
`emptyingError` says how many.

With the CLI: `strato bucket create`, `list`, `get`, `update`, `empty`, `delete` and `labels`.

## Access keys

An access key lets an S3 client use some of the project's buckets. This needs
`objectstorage:createKey` on the project and, on each bucket, `bucket:readObjects`, with
`bucket:writeObjects` for a key that writes. The editor role has all three.

```bash
curl -X POST "$STRATO/api/projects/$PROJECT/object-storage/$SITE/keys" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{
    "name": "backup", "access": "readWrite", "bucketIds": ["'$BUCKET'"]
  }'
```

The answer has `accessKeyId` and `secretAccessKey`. It is the only one with the secret, so store it
right away. The key works once its `status` is `ready`, usually after a few seconds.

| Field | Meaning |
| --- | --- |
| `access` | `read`, or `readWrite` to write and delete objects as well |
| `bucketIds` | Up to 50 buckets of the project |
| `expiresAt` | The gateway refuses the key from then on. Without it, the key has no end |

Clients use the site's `endpoint` with path-style addresses:

```bash
AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url https://s3.example.com s3 ls s3://assets
```

No key can create or delete a bucket, change its settings, or list the project's buckets.

To replace a key, `POST .../keys/{id}/rotate`. It answers with a new key that can do the same, and the
old one keeps working for `overlapHours`, a day unless you say otherwise. With `0` it is revoked at
once.

`DELETE .../keys/{id}` revokes a key. The gateway refuses it once the entry has disappeared, which
takes longer while the gateway or its agent can't be reached.

A key keeps working when the person who made it leaves or loses access, so revoke it then. The audit
log records who created and revoked each key.

With the CLI: `strato bucket key create`, `list`, `get`, `rotate` and `revoke`.

## Let a VM use a bucket without a key

A VM can use buckets of its project with its own identity. Nobody has to put an access key on it, and
AWS SDKs in the VM find temporary credentials by themselves.

```bash
curl -X PUT "$STRATO/api/vms/$VM/buckets/$BUCKET" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{"access": "read"}'
```

This needs `vm:update` on the VM and what an access key for the bucket would take. Everyone who can
enter the VM can then use the bucket. `access` is `read` or `readWrite`.

The answer, and `GET /api/vms/{id}/buckets`, show how far it is:

- `status` is `ready` once the gateway knows of it. If it is `error`, `lastError` says why.
- `issue` says why the VM can't get credentials all the same, for example because its instance
  metadata is off.

In the VM, set the endpoint and use any AWS SDK or the AWS CLI, version 2.13 or later:

```bash
export AWS_ENDPOINT_URL_S3=https://s3.example.com AWS_REGION=us-east-1
aws s3 ls s3://assets
```

With some SDKs you have to turn on path-style addresses as well. If a private CA signed the gateway's
certificate, the VM has to trust it.

`DELETE` on the path of the bucket takes the access away, also from credentials that the VM already
has. That takes a few seconds, or longer while the gateway or its agent can't be reached: `status` is
`deleting` or `pending` until then. Deleting the VM or the bucket does the same.

Only QEMU VMs with [instance metadata](../guide/instance-metadata.md) can do this, and all buckets of a
VM have to be at the same site. Sandboxes can't.

In the web UI, the VM's page has a list of its buckets. With the CLI: `strato vm buckets show`, `grant` and
`revoke`.

### Prepare the gateway for it

The gateway has to give out temporary credentials. That takes a key of 16 characters, which it
encrypts them with:

```bash
ceph config set client.rgw rgw_sts_key "$(openssl rand -hex 8)"
ceph config set client.rgw rgw_s3_auth_use_sts true
ceph orch restart rgw.<service>
```

It also has to reach `https://<Strato>/api/public/identity`, trust the certificate there, and Strato
must sign its tokens with RSA keys. See
[Let other services take a VM's token](./guest-identity.md#let-other-services-take-a-vm-s-token). You
don't need to change `GUEST_IDENTITY_AUDIENCES`.

Without this, the VM's access gets the `status` `error`. The rest of object storage doesn't need it.

## Reach it from networks without external access

A network can have a private way to the site's gateway. Its guests then use buckets without external
access, and object traffic of the others takes this shorter way too:

```bash
curl -X PUT "$STRATO/api/networks/$NETWORK" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{"privateObjectStorage": true}'
```

Guests keep using the same `endpoint`. The network's DNS resolver answers its name with an address on
the guest's own host, and the host passes the connections on to the gateway. TLS stays between the
guest and the gateway.

This needs:

- An `endpoint` with a DNS name, not an IP address.
- The network's built-in resolver, and guests that use it.
- CoreDNS and nftables on each host, which the agent's installer sets up, and a route from each host to
  the `endpoint`.
- An outgoing rule for the endpoint's TCP port to `169.254.0.0/16`, if a guest's security groups restrict
  outgoing traffic.

`privateObjectStorageWarning` on the network says if something of this is missing that Strato can see.
If a zone of the network has exactly the endpoint's name, that zone wins and guests don't get the
private way.

The gateway sees the host's address instead of the guest's. When an agent restarts, for example for an
update, open connections end and clients have to try again. A host passes on up to 2048 connections at a
time, and at most 1024 of one network. If the agent's service was installed by an older version, the limit
is 256 and 128 until you run the installer again.

In the web UI, it is **Private object storage** in a network's settings. With the CLI:
`strato network update <id> --private-object-storage`.

## Remove it

`DELETE /api/sites/{id}/object-storage` makes Strato forget the gateway and its key. It is refused
while projects have space there. If the gateway is gone for good, add `?abandonAccounts=true`: Strato
then forgets their accounts and buckets too and frees their quota, but deletes nothing on the gateway.
Access keys that projects have for it then keep working there, and Strato can no longer revoke them.

The gateway and everything in it stay as they are. Delete the user there if nothing else uses it. A
site can't be deleted while it has a gateway.

## Move it

You can change `endpoint` and `adminEndpoint` at any time, but they must lead to the same Ceph
cluster while projects have space on it. The agent compares the cluster's ID before it touches an
account, and reports an error if it finds another one.
