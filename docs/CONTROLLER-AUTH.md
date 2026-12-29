# Controller request authentication

The runner and `mondek-policy` accept generic HTTP authentication headers through `MONDEK_CONTROLLER_HEADERS_FILE`. This is gateway authentication, not Mondek user management or runner-specific authorization. Gateway access does not bind requests to a particular runner installation. Use it only within a trusted operator boundary.

## Private file format

```json
{
  "origin": "https://monitoring.example.test",
  "headers": {
    "Authorization": "Bearer YOUR_GATEWAY_TOKEN"
  }
}
```

Use the header names and values required by your gateway. Require a regular file readable by the process, with no group/other permissions (normally mode `0600`). The bounded file must contain exactly `origin` and `headers`. The origin must match the request's scheme, hostname and port. URL user information is refused. Header names are case-insensitively unique. Protocol-controlled headers, control characters, duplicate JSON keys and oversized files are rejected. With no headers file configured, local HTTP development continues unchanged.

Every HTTP helper reads the file afresh, so atomically replacing it rotates credentials without restarting the process. Requests already in flight may still use the previous token. Credentials are not put in command arguments, journalled request envelopes, inventory or policy plan files. Datasource HTTP requests do not use these headers. Consumer code runs under the runner's account and is trusted code; this is not a secret isolation boundary against that code.

All runner HTTP exchanges refuse redirects, including redirects to the same origin. The policy CLI also refuses redirects. HTTP 401/403 produces an access-denied diagnostic; authenticated HTTP failures omit the response reason/body to avoid reflecting credentials from a gateway error. Invalid local credential files produce an actionable configuration error without including their contents. Existing retry, execution and journal behavior remains intact; access failures do not count as successful delivery.

### Runner headers on a private HTTP connection

The runner requires HTTPS for headers from the file by default. To send them on an isolated private HTTP link, set `MONDEK_RUNNER_ALLOW_HTTP_HEADERS=true` in the runner's environment. Set the same HTTP origin in the header file and in `MONDEK_CONTROLLER_URL`, for example `http://monitoring.internal.example.test:8080`. Header values travel in cleartext over HTTP. If the runner uses an HTTP proxy for other requests, add the controller hostname to `NO_PROXY` to keep these requests on the direct private link. This setting also applies to the runner's `doctor` probes. `mondek-policy` continues to require HTTPS for headers from the file.

## Address-family fallback

Runner controller requests stagger TCP connection attempts by 250 milliseconds and interleave resolved IPv6/IPv4 candidates, preserving resolver order within each family. A nonresponsive preferred address no longer consumes the whole request deadline before the other family is tried. At most 16 resolved candidates are attempted, and losing sockets are closed. The existing helper-process deadline still bounds DNS, connection attempts, TLS and response reads. Only TCP is raced: one winning connection performs TLS and sends one HTTP request. Certificate/hostname errors and HTTP failures do not trigger a second submission; redirect refusal and origin-bound headers remain unchanged. This does not repair a broken IPv6 network, race TLS handshakes, change datasource HTTP clients or alter control/observation admission semantics.

## Gateway configuration

For a hosted installation, protect all operator HTTP routes and `/live` WebSocket connections, including their upgrade requests. Restrict direct origin access to the gateway, for example by binding to loopback behind a local proxy or using firewall rules, so clients cannot bypass those access checks. Protecting only the initial page load is insufficient.

Configure machine access for all seven runner endpoints. Allow `/api/v1/runner/inventory`, `/api/v1/runner/inventory/urgency-v1`, `/api/v1/runner/inventory/context-v1`, `/api/v1/runner/control`, `/api/v1/runner/observations`, `/api/v1/runner/observations/context-v1` and `/api/v1/runner/state`. Allow 4 MiB submissions on all three inventory paths. An exact route for ordinary inventory may exclude the urgency path. Keep browser login and machine authentication separate. Gateways may match more specific path policies independently of the root policy; verify the complete gateway-to-origin route, including credential audience checks where applicable. Keep credentials outside source control and runner journals.

`mondek-policy` uses the same private file format, but operator access to `/api/v1/configuration/*` needs an explicit gateway policy and appropriate credentials. Runner endpoint access alone does not grant configuration access. See [runner deployment](RUNNER-DEPLOYMENT.md) for installed-consumer and state handling.

Hosted access modes disable HTTP method override. Gateways and clients send the actual HTTP method when calling an API route.

## Gateway-managed machine API access

In hosted access modes, an independently authenticated client can use the existing v1 JSON API without a browser session. Set `MONDEK_MACHINE_API_CONFIG_FILE` to a JSON file readable by the controller with mode `0600` or `0400`. Each named client has an explicit list of OpenAPI operation IDs. Mondek rejects unknown or non-GET operations, repeated client names and repeated credentials at startup. Omitting the file leaves machine API access unavailable. Restart the controller to apply changes.

Use the [signed service identity configuration](#cloudflare-service-auth-for-machine-api-reads) in Cloudflare mode. In Pomerium and OIDC gateway modes, configure a distinct gateway-to-controller hop secret per client.

```json
[
  {
    "name": "incident-display",
    "token": "<generated gateway hop secret>",
    "operations": ["listHealthIncidents", "listMonitoringLossIncidents"]
  }
]
```

In the hop-secret configuration, generate a random URL-safe value for each client, for example with `openssl rand -hex 32`. The client authenticates to the gateway using its own credential. The gateway chooses the machine access route, removes any client-supplied `X-Mondek-Ingress`, and sets it to the configured hop secret only after authenticating the named client. Keep the controller private to the configured gateways. Revoke client credentials independently at the gateway.

Mondek checks the matched v1 `GET` operation before dispatch and rejects repeated or out-of-scope credentials. A machine credential cannot reach LiveView, the runner transport, configuration Git, MCP or write operations. Each grant covers every record and evidence field exposed by that operation, with its normal filters and pagination. Grant detail operations only to clients that need their evidence. Operator browser sessions can use those API routes when the gateway admits the browser to them. [HTTP operation catalog](../contracts/http/v1/openapi.json)

## Configuration Git trust boundary

Configuration Git operates on one complete repository per installation. A Git client with read access can inspect its complete current tree and retained Git history. A Git client with write access can propose an update to the whole main tree. The controller validates the resulting tree and treats omission as removal. Configure access only for people or services trusted with that scope. A gateway policy for one source or environment cannot turn the repository into a scoped view. Filtered history and partial-tree pushes require their own protocol and repository design.

| Git operation | Repository grant |
| --- | --- |
| Upload-pack advertisement, clone or fetch | Read |
| Receive-pack advertisement or push | Write |

Read and write are distinct grants in the access model. Operators who push normally need both so they can fetch and reconcile concurrent changes. The current shared configuration Git credential grants both, preserving existing clients during file rotation and gateway compatibility work. Separate enforcement by grant belongs to the controller authorization rollout. The shared credential identifies the Git access channel. Attribute a write to an individual only when a future verified principal is bound to the request. Commit author and committer fields are client-supplied metadata.

Authorize each `info/refs` advertisement according to its validated `service` query. Each RPC independently enforces its grant, even if the client already received a successful advertisement. Mondek verifies the repository credential on every smart HTTP request. Direct clients use Basic authentication with username `mondek`.

Configuration Git supports an authoritative token file and an opt-in dedicated `X-Mondek-Git-Token` credential for gateways that consume `Authorization`. A configured file remains authoritative while missing or invalid. In dedicated-header mode, a present header is authoritative. Invalid or repeated values fail the repository check, and Basic clients can omit the dedicated header. Both transports verify the same configured token.

Protect the entire `/configuration.git` path and its subpaths with the outer gateway policy. Restrict direct access to the controller origin when relying on the gateway. The gateway authenticates the outer identity and forwards only allowed requests. Mondek does not interpret unverified proxy identity headers as principals. Treat the dedicated Git header as a credential at every hop and exclude it from request logs and traces. Configure the gateway to forward exactly one value without rewriting it.

See the [configuration Git guide](CONFIGURATION-GIT.md) for client setup and whole-tree validation.

## Read-only connection diagnostic

Execute as the runner's account with the same connection settings:

```sh
mondek-runner doctor --controller https://monitoring.example.test \
  --headers-file /var/lib/mondek/controller-auth.json
```

The defaults are `MONDEK_CONTROLLER_URL` and `MONDEK_CONTROLLER_HEADERS_FILE`. This performs GET requests to the seven POST-only runner routes. It neither registers a runner nor writes inventory, observations or journal state. Each request has an eight-second total deadline including DNS and body reads (`--timeout` accepts 1–30 seconds). Redirects are refused. Output includes only safe error categories, HTTP status, supported gateway request identifiers and bounded error codes when available; it never prints authentication headers, file contents, response bodies or redirect locations.

An older gateway may reject the two context probes even when undeclared checks work. Verify both POST paths before adding context. A hosted 0.0.20 controller can reject the new urgency probe with 403, causing the updated doctor to exit 1 even when ordinary publication works. Upgrade the controller first, then verify the new route through the gateway.

A 404/405 is reported as `reachable_unverified`: a server responded to the GET probe, but neither controller identity nor successful POST registration is established. Even an intermediary can generate that response. Exit 0 means all five probes reached this limited result; exit 1 means at least one endpoint needs investigation; exit 2 means the command/settings could not be used. Confirm actual `controller_ready` events and visible runner coverage afterwards.

| Evidence | Next step |
| --- | --- |
| `authentication_file` | Check the configured path, file owner/mode, JSON structure and exact HTTPS origin as the runner account. Do not print its contents. |
| DNS, connection or TLS failure | Check hostname resolution, outbound connectivity and certificate trust on the runner host. |
| Redirect | Check the matched gateway application and machine-access policy; the runner will not follow a login redirect. |
| HTTP 401/403 | Correlate available request identifiers and error codes with gateway security events. Check machine-access policy, credential audience and origin middleware. A 403 alone cannot identify which component rejected the request. |
| `reachable_unverified` | Check real inventory/control/observations journal events and the controller UI. This probe intentionally does not submit a fake runner. |

## Verification boundary

Local tests use real HTTPS, trusted test certificates and the normal bounded subprocess clients. They exercise runner endpoints, policy requests, rejection, credential rotation, redirect refusal, malformed files, read-only diagnostics, journal retry and recovery logging. The [gateway acceptance harness](../tests/e2e/README.md) uses two independent synthetic observers. Local coverage does not establish a deployed installation's gateway policy, reboot recovery or token rotation; verify these in the operator's own environment.

## Cloudflare Access browser sign-in

Use a controller image built with this Cloudflare assertion integration. The published 0.0.11 image predates hosted access and ignores these settings. Set `MONDEK_DEPLOYMENT_MODE=true`, configure `MONDEK_PUBLIC_URL` as the external HTTPS origin, and select `MONDEK_ACCESS_MODE=cloudflare`. Set `MONDEK_CLOUDFLARE_ISSUER=https://example.cloudflareaccess.com` and `MONDEK_CLOUDFLARE_AUDIENCE` to the root browser application's AUD tag. Mondek derives the signing-key URL from the issuer. Configure an Access Allow policy for trusted operators on the root app, including `/live/websocket`. The downstream proxy must preserve the external `Host`, forward the single `Cf-Access-Jwt-Assertion` header and set the trusted HTTPS forwarding protocol.

Keep the controller and the proxy's Tunnel-facing listener private to their configured upstreams, for example on loopback or an isolated backend network. Access assertions are bearer credentials while valid. This network boundary prevents a caller from replaying an assertion directly at the origin and bypassing edge policy. Configure Tunnel ingress with Access validation for the intended team and application AUDs. Keep assertions and hop credentials out of logs. [Tunnel origin Access validation](https://developers.cloudflare.com/tunnel/reference/origin-parameters/#access)

When upgrading from a Cloudflare configuration that used `MONDEK_OPERATOR_INGRESS_TOKEN`, remove that setting and remove operator and machine API hop injection from the proxy. The controller rejects the former setting in Cloudflare mode. Strip any client-supplied `X-Mondek-Ingress` on these routes. If a machine API config file was in use, replace its `token` entries with the signed identity fields below.

The separately admitted runner, policy, Git and private read-only MCP routes use their existing `MONDEK_RUNNER_INGRESS_TOKEN`, `MONDEK_POLICY_INGRESS_TOKEN`, `MONDEK_GIT_INGRESS_TOKEN` and `MONDEK_MCP_INGRESS_TOKEN` settings. A trusted proxy can set a distinct hop secret for the exact route after authenticating the client. If the private route is behind its own Access policy, validate that application's dedicated audience on the Tunnel route before setting the hop credential. Remove `Cf-Access-Jwt-Assertion` when forwarding those separately authenticated requests to Mondek. The listener rejects requests combining an Access assertion with a Mondek hop header. Git still checks its repository credential.

After a verified full-page visit, Mondek issues a host-only Secure, HttpOnly, SameSite=Lax session cookie with an opaque identifier. The server stores its digest and expires it after at most 30 minutes or when the original assertion expires. Subsequent protected HTTP requests and WebSocket upgrades need a valid Access assertion for the same subject and an active Mondek session. Unsafe operator JSON requests also require the page's CSRF token in `X-CSRF-Token`. LiveView uses Phoenix's own origin and CSRF checks and is bounded by the assertion expiry observed on upgrade. Verified audit actor IDs use the provider and a fingerprint of its issuer and subject. Operator permissions match the existing trusted-operator permission set.

**Sign out of Mondek** revokes its session and disconnects its live views. The Access session can still authorize a new visit. To end that session too, use Cloudflare Access logout. Local acceptance uses synthetic user and service assertions, a local signing-key service and actual HTTP and WebSocket connections. Live Cloudflare forwarding for both applications, including the upgrade, policy denial, upstream logout and the live private MCP path remain rollout checks. [Cloudflare Access JWT validation](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/validating-json/) · [Cloudflare session management](https://developers.cloudflare.com/cloudflare-one/access-controls/access-settings/session-management/)

### Cloudflare Service Auth for machine API reads

Put the existing API paths under a more specific Access application with its own AUD and a Service Auth policy for the selected service token. Configure the exact collection and detail paths required by the client. The path policy takes precedence over the root browser policy. The client keeps its URL and authenticates to Access with its service token. The proxy forwards the Access assertion and can strip the original service credentials after Access has authenticated the request. [Cloudflare path precedence](https://developers.cloudflare.com/cloudflare-one/access-controls/policies/app-paths/) · [Cloudflare service tokens](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/)

Use `MONDEK_MACHINE_API_CONFIG_FILE` to bind the machine application's AUD and service token Client ID to a named API grant. Mondek verifies the team signature and lifetime and matches the single audience and signed `common_name` against this entry. Cloudflare assertions can express that single audience as a string or a one-element array. The browser AUD cannot be used in a machine grant. Keep the service token secret at the caller. [RFC 7519 §4.1.3](https://www.rfc-editor.org/rfc/rfc7519#section-4.1.3)

```json
[
  {
    "name": "incident-display",
    "audience": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "client_id": "synthetic-incident-reader.access",
    "operations": ["listHealthIncidents", "listMonitoringLossIncidents"]
  }
]
```

The configuration above permits only the two collection reads. On the same public hostname, the more specific machine app makes its configured URLs service-only. Even a human admitted by that app would receive its machine AUD, which cannot establish operator access. If both clients need the same paths, use a separately protected machine hostname and forward both hostnames to the same controller. For immediate origin-side revocation, remove the grant and restart Mondek. Mondek's local signature check has no live Access revocation lookup. [Cloudflare application token claims](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/application-token/)

For origin denials, correlate the `cloudflare_machine_auth_denied` warning with the request using `cf_ray`. The warning records the controller version and, on packaged release and edge images, the source revision. The fixed `reason` is the authorization decision. The separate `checks` fields show the outcomes of diagnostic checks, including tests that could run after the decision. A check can be skipped. Independent signing-key lookups use a separate cache with the same limits as authorization and run after Mondek sends its denial response.

The `aud` fields describe the received shape and array count, whether any audiences match the operator or a configured machine app, and whether an exact audience and Client ID pair has a grant. `checks.route_grant` tells whether a matching pair would cover the requested route. These comparisons do not grant access. `signature_verified` reports cryptographic verification. `claims_verified` additionally requires the configured issuer to match. Read timestamp results separately.

The log includes at most four 64-character lowercase hex audiences, and only when the signature and issuer are verified. It records malformed entries by type and string byte length, capped at four with a separate truncation flag. For `common_name` and `sub`, it reports presence and type, with an empty-string flag for `sub`. The warning omits JWTs, other raw claims, key IDs, credentials, other headers and the request URL. [Cloudflare Ray header](https://developers.cloudflare.com/fundamentals/reference/http-headers/#cf-ray)

| Reason | Check |
| --- | --- |
| `assertion_missing`, `assertion_header_count_invalid`, `conflicting_credentials` | Check that the proxy forwards exactly one Access assertion and strips any Mondek hop header on the machine API route. |
| `jwt_format_invalid`, `jwt_header_invalid` | Check compact JWT encoding, then the expected signing algorithm, key ID and supported JWT headers. |
| `jwt_issuer_invalid`, `jwt_timestamps_invalid` | Check the configured Access team and token lifetime or clock. |
| `cloudflare_type_invalid`, `cloudflare_aud_invalid`, `cloudflare_common_name_invalid` | Check for an application token with a single audience and a string service token Client ID. |
| `cloudflare_sub_invalid`, `service_sub_missing`, `service_sub_nonempty`, `service_sub_invalid` | Check the subject shape. An Access user assertion requires a valid user subject. A service assertion requires an empty string. |
| `jwt_signing_keys_unavailable`, `jwt_signing_key_not_found`, `jwt_signature_invalid` | Distinguish an unavailable usable key set, a key absent from the usable set, and a signature that fails with the selected key. |
| `service_audience_unconfigured`, `service_identity_mismatch` | Check the configured machine application audience and the Client ID registered for it. |
| `route_grant_missing` | Check the configured GET operation grant and the request's canonical method and path. |

## Pomerium browser sign-in and remote MCP

Use the [Pomerium integration](POMERIUM-OPERATOR-MCP.md) for a shared application hostname with browser SSO and delegated read-only MCP OAuth. The integration uses a private gateway hop and separate browser and MCP credentials.

## OIDC browser sign-in through a gateway

Set `MONDEK_DEPLOYMENT_MODE=true`, `MONDEK_ACCESS_MODE=oidc_gateway` and `MONDEK_PUBLIC_URL` to the external HTTPS origin. Give the gateway a dedicated OIDC browser client. Set `MONDEK_OIDC_ISSUER` to the exact issuer URL from the client's provider, `MONDEK_OIDC_CLIENT_ID` to that client ID and `MONDEK_OIDC_JWKS_URL` to the provider's signing-key URL. The issuer and JWKS URL must use HTTPS and cannot contain credentials, a query or a fragment. Preserve the issuer's path and trailing slash exactly. Mondek verifies RS256 ID tokens carrying the configured client ID as their sole audience and checks that any `azp` claim matches that client ID. [OIDC ID token validation](https://openid.net/specs/openid-connect-core-1_0.html#IDTokenValidation)

The gateway owns interactive login, callback binding and the explicit operator admission policy. Validate state against the initiating browser and use S256 PKCE, OIDC nonce validation, or both to bind the code flow. After authenticating a browser session, the gateway replaces incoming `X-Mondek-OIDC-ID-Token` and `X-Mondek-Ingress` headers with the raw ID token from that gateway session and the private `MONDEK_OPERATOR_INGRESS_TOKEN` value. Keep the controller private to that gateway and preserve the external `Host` and HTTPS protocol. Apply the same rules to HTTP and the `/live/websocket` upgrade. Accept only the gateway's stored ID token as operator proof. Disable client bearer login on the browser route, and reserve the OIDC client audience for this integration. Mondek binds its revocable browser session and audit actor to the verified issuer and subject. The separate machine API grants and private MCP transport retain their own credentials. [OAuth 2.0 security best practices](https://www.rfc-editor.org/rfc/rfc9700.html#section-2.1.1)

The [OAuth2 Proxy example](../tests/deployment/operator_sso/oauth2-proxy.yaml.in) uses the pinned 7.15.6 alpha configuration to inject the stored `id_token` and the private hop secret. It enables S256 and nonce validation. The fixture restricts access to an approved synthetic identity, then verifies attribution through real HTTP and LiveView connections. It uses local Dex and Chrome via the same disposable stack as the [Pomerium qualification](POMERIUM-OPERATOR-MCP.md#local-qualification). [OAuth2 Proxy header injection](https://oauth2-proxy.github.io/oauth2-proxy/configuration/alpha-config/#how-to-inject-custom-headers)

```sh
devenv shell -- bash tests/deployment/operator_sso/run.sh oauth2-proxy
```

The [Envoy Gateway integration](ENVOY-OPERATOR-MCP.md) uses the same OIDC gateway contract and can serve a separate delegated MCP OAuth route on the same hostname.
