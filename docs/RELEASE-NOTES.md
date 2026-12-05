# Mondek 0.0.12

Controller and SDK versions are both `0.0.12`, with Git tag `v0.0.12` and controller image tag `0.0.12`. Mondek remains experimental. Run matching controller and SDK versions.

## Operator and service access

- Hosted browser SSO supports Cloudflare Access, Pomerium and compatible OIDC gateways. Mondek verifies operator identity, applies revocable sessions to HTTP and LiveView, and attributes operator actions to the verified subject.
- Give named machine clients specific read-only API operations. Cloudflare Access can identify them directly from signed service assertions.
- Pomerium supports delegated OAuth for read-only MCP on the operator hostname. Private read-only MCP remains available separately.
- For an isolated private HTTP connection, runners can explicitly opt in to file-backed authentication headers. HTTPS remains the default. [Access and runner setup](CONTROLLER-AUTH.md)

## Other changes

- The favicon counts only unacknowledged incidents.
- The controller updates `db_connection` to 2.10.3. [CVE-2026-133555](https://osv.dev/vulnerability/EEF-CVE-2026-133555)

## Upgrading

Back up PostgreSQL and complete runner state directories before updating both components. Controller startup adds operator session storage. Existing installations can keep using their trusted gateway setup and enable hosted SSO separately. [Upgrade guidance](UPGRADING.md#0012-operator-sso-and-gateway-access)
