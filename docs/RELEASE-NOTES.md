# Mondek 0.0.13

Controller and SDK versions are both `0.0.13`, with Git tag `v0.0.13` and controller image tag `0.0.13`. Mondek remains experimental. Run matching controller and SDK versions.

## Cloudflare Access

- Accept a string or a one-element string array as the sole audience in a signed Access assertion. Service requests still require an exact audience and Client ID match and an explicit GET operation grant.
- Correlate machine API denials with Cloudflare using the Ray ID, controller build and fixed reason code. The log shows verification and grant checks and the received audience shape. It includes up to four well-formed audience values after signature and issuer verification and omits the JWT and credentials. [Cloudflare diagnostics](CONTROLLER-AUTH.md#cloudflare-service-auth-for-machine-api-reads)

## Upgrading

Back up PostgreSQL and complete runner state directories before updating both components. This release adds no database migration or required configuration change. [Upgrade guidance](UPGRADING.md#0013-cloudflare-access-compatibility-and-diagnostics)
