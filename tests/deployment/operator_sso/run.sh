#!/usr/bin/env bash
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

fixture_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$fixture_dir/../../.." && pwd)

export MONDEK_ACCESS_MODE
case "${1:-pomerium}" in
  pomerium)
    MONDEK_ACCESS_MODE=pomerium
    gateway=pomerium
    gateway_probe=/.well-known/pomerium/jwks.json
    actor_provider=pomerium
    actor_issuer=mondek.sso.test
    ;;
  oauth2-proxy)
    MONDEK_ACCESS_MODE=oidc_gateway
    gateway=oauth2-proxy
    gateway_probe=/ping
    actor_provider=oidc
    actor_issuer=https://idp.sso.test:18444
    export MONDEK_OIDC_ISSUER="$actor_issuer"
    export MONDEK_OIDC_CLIENT_ID=local-oidc-gateway
    export MONDEK_OIDC_JWKS_URL="$actor_issuer/keys"
    ;;
  *) printf 'Usage: %s [pomerium|oauth2-proxy]\n' "$0" >&2; exit 2 ;;
esac

# The host-origin and loopback OAuth callback ports must be free as well as Compose's ports.
python3 - <<'PY'
import socket
for port in (18443, 18444, 18446, 18500, 18888):
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
        except OSError as error:
            raise SystemExit(f"Cannot bind acceptance port {port}: {error.strerror}") from error
PY

umask 077
export MONDEK_SSO_WORK
MONDEK_SSO_WORK=$(mktemp -d)
project="mondek-sso-$(openssl rand -hex 5)"
compose=(docker compose --project-name "$project" --profile "$gateway" -f "$fixture_dir/compose.yaml")
origin_pid=
cleanup() {
  if [[ -n "$origin_pid" ]]; then
    kill "$origin_pid" 2>/dev/null || true
    wait "$origin_pid" 2>/dev/null || true
  fi
  "${compose[@]}" down --volumes --timeout 5
  rm -rf -- "$MONDEK_SSO_WORK"
}
trap cleanup EXIT

export MONDEK_OPERATOR_INGRESS_TOKEN
export MONDEK_SYNTHETIC_PASSWORD MONDEK_SSO_DB_PASSWORD SECRET_KEY_BASE
MONDEK_OPERATOR_INGRESS_TOKEN=$(openssl rand -hex 32)
if [[ "$gateway" == pomerium ]]; then
  export MONDEK_REMOTE_MCP_INGRESS_TOKEN
  MONDEK_REMOTE_MCP_INGRESS_TOKEN=$(openssl rand -hex 32)
else
  export MONDEK_SSO_PROXY_COOKIE_SECRET
  MONDEK_SSO_PROXY_COOKIE_SECRET=$(openssl rand -base64 32 | tr '+/' '-_')
fi
MONDEK_SYNTHETIC_PASSWORD=$(openssl rand -hex 16)
MONDEK_SSO_DB_PASSWORD=$(openssl rand -hex 32)
SECRET_KEY_BASE=$(openssl rand -hex 64)
oidc_secret=$(openssl rand -hex 32)
if [[ "$gateway" == oauth2-proxy ]]; then
  export MONDEK_SSO_OIDC_CLIENT_SECRET="$oidc_secret"
fi
proxy_secret=$(openssl rand -base64 32)
cookie_secret=$(openssl rand -base64 32)
htpasswd=$(command -v htpasswd || printf '%s\n' /usr/sbin/htpasswd)
password_hash=$("$htpasswd" -nbBC 10 synthetic "$MONDEK_SYNTHETIC_PASSWORD" | cut -d: -f2)

cd "$MONDEK_SSO_WORK"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=Mondek disposable test root' \
  -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
  -addext 'subjectKeyIdentifier=hash' -keyout ca.key -out ca.pem 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=mondek.sso.test' \
  -keyout tls.key -out tls.csr 2>/dev/null
cat > tls.ext <<'CERT'
subjectAltName=DNS:mondek.sso.test,DNS:authenticate.sso.test,DNS:idp.sso.test
extendedKeyUsage=serverAuth
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
authorityKeyIdentifier=keyid,issuer
subjectKeyIdentifier=hash
CERT
openssl x509 -req -days 2 -in tls.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
  -out tls.pem -extfile tls.ext 2>/dev/null
openssl ecparam -genkey -name prime256v1 -noout -out signing.pem

sed -e "s|@OIDC_SECRET@|$oidc_secret|g" -e "s|@PASSWORD_HASH@|$password_hash|g" \
  "$fixture_dir/dex.yaml.in" > dex.yaml
if [[ "$gateway" == pomerium ]]; then
  sed -e "s|@OIDC_SECRET@|$oidc_secret|g" -e "s|@PROXY_SECRET@|$proxy_secret|g" \
    -e "s|@COOKIE_SECRET@|$cookie_secret|g" -e "s|@OPERATOR_TOKEN@|$MONDEK_OPERATOR_INGRESS_TOKEN|g" \
    -e "s|@REMOTE_MCP_TOKEN@|$MONDEK_REMOTE_MCP_INGRESS_TOKEN|g" \
    "$fixture_dir/pomerium.yaml.in" > pomerium.yaml
else
  sed -e "s|@OIDC_SECRET@|$oidc_secret|g" "$fixture_dir/oauth2-proxy.yaml.in" > oauth2-proxy.yaml
  printf '%s' "$MONDEK_OPERATOR_INGRESS_TOKEN" > operator-hop
  printf '%s\n' 'allowed@example.test' > authorized-emails
  chmod 644 oauth2-proxy.yaml operator-hop authorized-emails
fi
# The nonroot containers receive only the individual files their profiles use.
chmod 644 ca.pem tls.pem tls.key dex.yaml

cat > inetrc <<'INETRC'
{lookup, [file,native]}.
{host, {127,0,0,1}, ["mondek.sso.test", "authenticate.sso.test", "idp.sso.test"]}.
INETRC
export ERL_INETRC="$MONDEK_SSO_WORK/inetrc" MONDEK_LOCAL_CA="$MONDEK_SSO_WORK/ca.pem"
export PGHOST=127.0.0.1 PGPORT=18446 PGUSER=mondek PGPASSWORD="$MONDEK_SSO_DB_PASSWORD"
export MONDEK_TEST_DATABASE=mondek_sso_acceptance MIX_ENV=test
export MONDEK_DEPLOYMENT_MODE=true MONDEK_PUBLIC_URL=https://mondek.sso.test:18443
export MONDEK_NOTIFICATION_ADAPTER=off MONDEK_BIND_ADDRESS=127.0.0.1 PORT=18500

"${compose[@]}" up --detach --wait --wait-timeout 60
cd "$repo/controller"
mix ecto.migrate --quiet
mix run --no-start "$fixture_dir/serve.exs" > "$MONDEK_SSO_WORK/origin.log" 2>&1 &
origin_pid=$!
for _ in {1..30}; do
  if curl --noproxy '*' -fsS http://127.0.0.1:18500/health >/dev/null 2>&1 &&
    curl --noproxy '*' -fsS --cacert "$MONDEK_LOCAL_CA" --resolve mondek.sso.test:18443:127.0.0.1 \
      "https://mondek.sso.test:18443$gateway_probe" >/dev/null 2>&1; then
    break
  fi
  if ! kill -0 "$origin_pid" 2>/dev/null; then
    tail -30 "$MONDEK_SSO_WORK/origin.log" >&2
    exit 1
  fi
  sleep 1
done

uv run --no-project --script "$fixture_dir/client.py"

# Dex's static password connector encodes the user UUID and connector ID into
# its OIDC sub. The controller's actor formula uses the Pomerium issuer and sub.
actor_checked=$("${compose[@]}" exec -T postgres psql -U mondek -d mondek_sso_acceptance -At -v provider="$actor_provider" -v issuer="$actor_issuer" <<'SQL'
SELECT EXISTS (
  SELECT 1 FROM controls c JOIN operator_sessions s ON c.actor =
    :'provider' || ':' || translate(rtrim(encode(sha256(convert_to(s.issuer, 'UTF8') ||
      decode('00', 'hex') || convert_to(s.subject, 'UTF8')), 'base64'), '='), '+/', '-_')
  WHERE c.reason = 'Synthetic gateway acceptance' AND s.provider = :'provider' AND s.issuer = :'issuer'
    AND s.subject = 'CiQ4ZjRmZDM0ZS1kYzc0LTRhZWItOTg2OS0zY2YyMDNjMmU5ZmQSBWxvY2Fs'
);
SQL
)
[[ "$actor_checked" == t ]]
printf '%s\n' 'Audit record matches the verified synthetic OIDC subject.'
