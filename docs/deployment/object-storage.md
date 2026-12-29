# Object Storage

Strato can use a Ceph Object Gateway (RGW) that you already run as the S3 service of a site. You
register it once, and one of the site's agents looks after it from then on.

::: warning
Registering a gateway is the first part of object storage. Strato checks that it can manage the
gateway, but doesn't offer buckets on it yet.
:::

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
  --caps="accounts=*;buckets=*;users=*"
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

## Check that it works

`GET /api/sites/{id}/object-storage` shows `health`:

- `ok`: an agent can manage the gateway. `release` names its Ceph release.
- `error`: `lastError` says what is wrong, such as a missing capability, an old release or a
  certificate that isn't trusted. The agent looks again every minute.
- `unknown`: no agent has looked at these settings yet, or not for 15 minutes.
  `managingAgentIssue` says whether that is because no agent can.

If the managing agent goes offline, another one of the site takes over after five minutes.

## Remove it

`DELETE /api/sites/{id}/object-storage` makes Strato forget the gateway and its key. The gateway
and everything in it stay as they are. Delete the user there if nothing else uses it. A site can't
be deleted while it has a gateway.
