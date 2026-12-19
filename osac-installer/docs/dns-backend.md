# DNS Backend Configuration

The DNS backend controls how hosted clusters get their DNS records created and
deleted during provisioning. A pluggable dispatcher (`dns.api.dns`) delegates
to a configurable backend driver selected by the `DNS_CLASS` environment
variable.

For general AAP configuration see [AAP Configuration](aap-configuration.md).

## Supported Backends

| `DNS_CLASS` | Collection | Description |
|-------------|------------|-------------|
| `dns.route53.dns` (default) | `dns.route53` | AWS Route 53 |
| `dns.rfc2136.dns` | `dns.rfc2136` | RFC 2136 dynamic updates with TSIG, for BIND and compatible servers |
| `dns.noop.dns` | `dns.noop` | No-op — skips DNS record management |

The **noop** backend performs no DNS create or delete operations. It
logs a generic guidance message without exposing record names or
values, and returns success. Use it in lab or CI environments where
DNS is handled externally or where cluster domains are resolved
through other means (e.g., wildcard records, `/etc/hosts`, or a
local DNS server). Clusters provisioned with the noop backend are
not reachable by domain name unless the required records are created
out of band.

## ConfigMap Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `DNS_CLASS` | `dns.route53.dns` | Fully-qualified Ansible role name of the DNS driver |
| `DNS_ZONE` | Value of `EXTERNAL_ACCESS_BASE_DOMAIN` | DNS zone to operate in (e.g., `box.massopen.cloud`) |

For CaaS, `EXTERNAL_ACCESS_BASE_DOMAIN` and `HOSTED_CLUSTER_BASE_DOMAIN` must
both be set to the same value so public names match the HostedCluster
certificate domain. The installer rejects a missing or mismatched value and
prevents changing `EXTERNAL_ACCESS_BASE_DOMAIN`, `DNS_ZONE`, or `DNS_CLASS`
while any Cluster exists. Rolling back to a revision created before this guard
is not protected by it; delete every Cluster first.

## Route 53 Configuration

The default Route 53 backend requires AWS credentials to manage DNS records.

### Secret Variables

Values must be plaintext — the script base64-encodes them automatically.

| Variable | Description |
|----------|-------------|
| `AWS_ACCESS_KEY_ID` | AWS access key with Route 53 permissions |
| `AWS_SECRET_ACCESS_KEY` | AWS secret access key |

The AWS IAM user or role must have permissions to create, modify, and delete
records in the target Route 53 hosted zone.

## RFC 2136 Configuration

The RFC 2136 backend updates a DNS server directly. It works with BIND and
other servers that accept RFC 2136 dynamic updates signed with a TSIG key.

Set `DNS_CLASS` to `dns.rfc2136.dns` and configure these ConfigMap variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `DNS_RFC2136_SERVER` | — | IPv4 or IPv6 address of the primary DNS server. Required. |
| `DNS_RFC2136_PORT` | `53` | DNS server port. |
| `DNS_RFC2136_PROTOCOL` | `tcp` | Transport for updates, `tcp` or `udp`. |
| `DNS_RFC2136_KEY_NAME` | — | TSIG key name in DNS name form. Required. |
| `DNS_RFC2136_KEY_ALGORITHM` | `hmac-sha256` | `hmac-sha224`, `hmac-sha256`, `hmac-sha384`, or `hmac-sha512`. |
| `DNS_SERVER` | — | Optional server for the unsigned readiness query. Accepts an IP address or host name. |
| `DNS_ZONE` | `EXTERNAL_ACCESS_BASE_DOMAIN` | Zone configured on the DNS server. |

Set the TSIG secret in the Secret variables:

| Variable | Description |
|----------|-------------|
| `DNS_RFC2136_KEY_SECRET` | Base64-encoded TSIG secret. Required. |

The DNS server must allow signed updates for the zone from the OSAC AAP
workers. The driver validates the server, key name, algorithm, and record
names before it sends an update.

## DNS Interface

Each backend driver must implement two entry points:

- **`tasks/create.yaml`** — create or update a DNS record
- **`tasks/delete.yaml`** — delete a DNS record

Both receive the following variables:

| Variable | Type | Required | Default | Description |
|----------|------|----------|---------|-------------|
| `dns_zone` | str | yes | — | DNS zone to operate in |
| `dns_record_name` | str | yes | — | Fully qualified domain name |
| `dns_record_type` | str | no | `A` | Record type (`A` or `AAAA`) |
| `dns_record_value` | str | yes | — | Record value (IP address) |
| `dns_record_ttl` | int | no | `1800` | TTL in seconds |
| `dns_record_overwrite` | bool | no | `true` | Whether to overwrite an existing record |

The `delete` entry point only requires `dns_zone`, `dns_record_name`, and
`dns_record_type`.

## Adding a New DNS Backend

To add support for a new provider (e.g., Cloudflare):

1. Create a new collection at
   `collections/ansible_collections/dns/<provider>/roles/dns/` in the
   `osac-aap` repository.
2. Implement `tasks/create.yaml` and `tasks/delete.yaml` using the interface
   above.
3. Set `DNS_CLASS=dns.<provider>.dns` as an environment variable.

No changes to `dns.api` or any existing code are required.
