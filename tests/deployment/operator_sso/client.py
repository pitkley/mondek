# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# /// script
# requires-python = ">=3.13"
# dependencies = ["mcp==1.30.0", "playwright==1.61.0"]
# ///

import asyncio
import base64
import hashlib
import os
import socket
import ssl
from pathlib import Path
from urllib.parse import parse_qs, urlencode, urlsplit

import httpx
from cryptography import x509
from cryptography.hazmat.primitives import serialization
from mcp import ClientSession
from mcp.client.auth import OAuthClientProvider
from mcp.client.streamable_http import streamable_http_client
from mcp.shared.auth import OAuthClientInformationFull, OAuthClientMetadata
from playwright.async_api import async_playwright

ORIGIN = "https://mondek.sso.test:18443"
RESOURCE = ORIGIN + "/mcp"
MODE = os.environ["MONDEK_ACCESS_MODE"]
ENVOY = os.environ.get("MONDEK_SSO_ENVOY") == "1"
MCP_ISSUER = "https://oauth.sso.test:18445/realms/mondek"
CALLBACK = "http://127.0.0.1:18888/callback"
HERE = Path(os.environ["MONDEK_SSO_WORK"])
CA = ssl.create_default_context(cafile=str(HERE / "ca.pem"))
INIT = {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "initialize",
    "params": {
        "protocolVersion": "2025-11-25",
        "capabilities": {},
        "clientInfo": {"name": "Mondek local acceptance", "version": "1"},
    },
}
HEADERS = {"Accept": "application/json, text/event-stream"}

cached_resolve = socket.getaddrinfo


def local_resolve(host, *args, **kwargs):
    name = host.decode("ascii") if isinstance(host, bytes) else host
    if name in {
        "mondek.sso.test",
        "authenticate.sso.test",
        "idp.sso.test",
        "oauth.sso.test",
    }:
        host = "127.0.0.1"
    return cached_resolve(host, *args, **kwargs)


socket.getaddrinfo = local_resolve


class Storage:
    tokens = None
    registration = None

    async def get_tokens(self):
        return self.tokens

    async def set_tokens(self, tokens):
        self.tokens = tokens

    async def get_client_info(self):
        return self.registration

    async def set_client_info(self, client_info):
        self.registration = client_info


def certificate_pin() -> str:
    key = x509.load_pem_x509_certificate((HERE / "tls.pem").read_bytes()).public_key()
    spki = key.public_bytes(
        serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
    )
    return base64.b64encode(hashlib.sha256(spki).digest()).decode()


async def sign_in(page, url, email):
    response = await page.goto(url, wait_until="domcontentloaded", timeout=15_000)
    hostname = urlsplit(page.url).hostname
    if hostname in {"idp.sso.test", "oauth.sso.test"}:
        login = "login" if hostname == "idp.sso.test" else "username"
        await page.locator(f'input[name="{login}"]').fill(email, timeout=5_000)
        await page.locator('input[name="password"]').fill(
            os.environ["MONDEK_SYNTHETIC_PASSWORD"]
        )
        async with page.expect_navigation(
            wait_until="domcontentloaded", timeout=15_000
        ) as nav:
            await page.locator('[type="submit"]').click()
        response = await nav.value
    print(
        "navigation",
        urlsplit(page.url).hostname,
        urlsplit(page.url).path,
        response.status if response else None,
    )
    return response


async def oidc_bearer_checks(client, cookies, csrf):
    token = await client.post(
        "https://idp.sso.test:18444/token",
        auth=("local-oidc-gateway", os.environ["MONDEK_SSO_OIDC_CLIENT_SECRET"]),
        data={
            "grant_type": "password",
            "username": "allowed@example.test",
            "password": os.environ["MONDEK_SYNTHETIC_PASSWORD"],
            "scope": "openid email profile",
        },
    )
    assert token.status_code == 200, (
        f"synthetic OIDC token endpoint: {token.status_code}"
    )
    bearer = "Bearer " + token.json()["id_token"]
    response = await client.get(ORIGIN + "/guide", headers={"Authorization": bearer})
    assert oidc_bearer_denied(response), "bearer-only HTTP was admitted"

    mondek_cookie = next(
        cookie["value"] for cookie in cookies if cookie["name"] == "_mondek"
    )
    response = await client.get(
        ORIGIN + "/live/websocket?" + urlencode({"vsn": "2.0.0", "_csrf_token": csrf}),
        headers={
            "Origin": ORIGIN,
            "Connection": "Upgrade",
            "Upgrade": "websocket",
            "Sec-WebSocket-Version": "13",
            "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
            "Authorization": bearer,
            "Cookie": f"_mondek={mondek_cookie}",
        },
    )
    assert oidc_bearer_denied(response), (
        "bearer and Mondek cookie were admitted to WebSocket"
    )
    if ENVOY:
        forged_headers = {
            "X-Mondek-OIDC-ID-Token": token.json()["id_token"],
            "X-Mondek-Ingress": "synthetic-client-supplied-hop",
        }
        response = await client.get(ORIGIN + "/guide", headers=forged_headers)
        assert (
            response.status_code == 302
            and urlsplit(response.headers["location"]).hostname == "idp.sso.test"
        )
    print("browser: valid ID token as bearer denied on HTTP and WebSocket")


def oidc_bearer_denied(response):
    if ENVOY:
        return response.status_code == 403
    return (
        response.status_code == 302
        and urlsplit(response.headers["location"]).hostname == "idp.sso.test"
    )


async def browser_checks(browser, client):
    if ENVOY:
        response = await client.get(ORIGIN + "/guide")
        assert response.status_code == 302, "Envoy starts browser sign-in"
        location = urlsplit(response.headers["location"])
        params = parse_qs(location.query)
        assert location.hostname == "idp.sso.test" and location.path == "/auth"
        assert params.get("code_challenge_method") == ["S256"] and params.get("state")

    context = await browser.new_context()
    page = await context.new_page()
    sockets = []
    page.on("websocket", lambda ws: sockets.append(urlsplit(ws.url).path))
    response = await sign_in(page, ORIGIN + "/guide", "allowed@example.test")
    assert response.status == 200 and urlsplit(page.url).path == "/guide", (
        "allowed browser admission"
    )
    await page.wait_for_selector("[data-phx-main].phx-connected", timeout=12_000)
    assert "/live/websocket" in sockets, "real LiveView websocket"
    csrf = await page.locator('meta[name="csrf-token"]').get_attribute("content")
    cookies = await context.cookies(ORIGIN)
    if MODE == "oidc_gateway":
        await oidc_bearer_checks(client, cookies, csrf)
    browser_cookies = "; ".join(
        f"{cookie['name']}={cookie['value']}" for cookie in cookies
    )

    incidents = await client.get(
        ORIGIN + "/api/v1/incidents/health", headers={"Cookie": browser_cookies}
    )
    if MODE == "pomerium":
        check = await client.get(
            ORIGIN + "/api/v1/snapshot",
            headers={"Cookie": browser_cookies, "Authorization": "Bearer invalid"},
        )
        assert operator_denied(check, browser_session=True), (
            "browser route refuses bearer transport"
        )
        for query in ("pomerium_session=synthetic", "pomerium%5fsession=synthetic"):
            result = await client.get(
                ORIGIN + "/guide?" + query, headers={"Cookie": browser_cookies}
            )
            assert operator_denied(result, browser_session=True), (
                "browser route refuses session handles in queries"
            )
    filtered = await client.get(
        ORIGIN + "/guide?search=synthetic", headers={"Cookie": browser_cookies}
    )
    assert filtered.status_code == 200, (
        "browser route retains ordinary query parameters"
    )
    assert incidents.status_code == 200, "browser API admission"
    data = incidents.json()["data"]
    incident = data[0] if isinstance(data, list) else data["items"][0]
    path = ORIGIN + f"/api/v1/incidents/health/{incident['id']}/acknowledge"
    write = {
        "mode": "until_incident_ends",
        "revision": incident["acknowledgement_revision"],
        "attention_revision": incident["attention_revision"],
        "note": "Synthetic gateway acceptance",
    }
    write_headers = {"Cookie": browser_cookies, "X-CSRF-Token": csrf}
    if MODE == "oidc_gateway":
        write_headers |= {
            "X-Mondek-OIDC-ID-Token": "synthetic-client-supplied-token",
            "X-Mondek-Ingress": "synthetic-client-supplied-hop",
        }
    admitted = await client.post(path, headers=write_headers, json=write)
    assert admitted.status_code == 200, (
        f"operator acknowledgement {admitted.status_code}"
    )
    print("browser: sign-in, actual LiveView join, operator API mutation")

    denied_context = await browser.new_context()
    response = await sign_in(
        await denied_context.new_page(), ORIGIN + "/guide", "denied@example.test"
    )
    assert response.status == 403, "unapproved OIDC identity"
    await denied_context.close()
    return context, browser_cookies, csrf


def mcp_denied(response):
    if response.status_code in {400, 401, 403, 404}:
        return True
    if response.status_code == 200 and "json" in response.headers.get(
        "Content-Type", ""
    ):
        message = response.json()
        return isinstance(message.get("error"), dict) and "result" not in message
    return False


def operator_denied(response, browser_session=False):
    if response.status_code in {401, 403, 404}:
        return True
    if response.status_code == 302 and not browser_session:
        url = urlsplit(response.headers.get("Location", ""))
        return url.hostname == "authenticate.sso.test" or url.path.startswith(
            "/.pomerium/"
        )
    return False


class AuthorizationDenied(Exception):
    pass


async def with_oauth(browser, email, use_client):
    state = asyncio.get_running_loop().create_future()

    async def read_callback(reader, writer):
        try:
            line = await reader.readline()
            query = parse_qs(urlsplit(line.decode().split()[1]).query)
            if not state.done():
                if "code" in query and "state" in query:
                    state.set_result((query["code"][0], query["state"][0]))
                elif "error" in query:
                    error = query["error"][0]
                    known = {
                        "access_denied",
                        "invalid_request",
                        "invalid_scope",
                        "invalid_target",
                    }
                    state.set_exception(
                        RuntimeError(
                            f"OAuth callback: {error if error in known else 'authorization error'}"
                        )
                    )
            writer.write(
                b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 15\r\n\r\nLocal OAuth OK."
            )
            await writer.drain()
        finally:
            writer.close()
            await writer.wait_closed()

    oauth_context = await browser.new_context()

    async def redirect(url):
        endpoint = (
            MCP_ISSUER + "/protocol/openid-connect/auth"
            if ENVOY
            else ORIGIN + "/.pomerium/mcp/authorize"
        )
        assert url.startswith(endpoint + "?")
        if ENVOY:
            params = parse_qs(urlsplit(url).query)
            assert params["code_challenge_method"] == ["S256"]
            assert params["resource"] == [RESOURCE]
        response = await sign_in(await oauth_context.new_page(), url, email)
        if response.status == 403:
            raise AuthorizationDenied

    async def callback():
        return await asyncio.wait_for(state, 15)

    storage = Storage()
    if ENVOY:
        storage.registration = OAuthClientInformationFull(
            client_id="local-mcp-client",
            redirect_uris=[CALLBACK],
            token_endpoint_auth_method="none",
        )
    auth = OAuthClientProvider(
        RESOURCE,
        OAuthClientMetadata(
            client_name="Mondek local test",
            redirect_uris=[CALLBACK],
            token_endpoint_auth_method="none",
        ),
        storage,
        redirect_handler=redirect,
        callback_handler=callback,
        timeout=30,
    )

    async def trace_request(request):
        # Leave the query string, the headers and all bodies out of the fixture log.
        print(
            "MCP HTTP",
            request.method,
            request.url.host,
            request.url.port,
            request.url.path,
            flush=True,
        )

    try:
        async with await asyncio.start_server(read_callback, "127.0.0.1", 18888):
            async with httpx.AsyncClient(
                verify=CA,
                trust_env=False,
                auth=auth,
                timeout=30,
                event_hooks={"request": [trace_request]} if ENVOY else None,
            ) as oauth_http:
                result = await use_client(oauth_http)
    finally:
        await oauth_context.close()
    return storage, result


async def inspect_mcp(oauth_http):
    async with streamable_http_client(RESOURCE, http_client=oauth_http) as (
        read,
        write,
        _,
    ):
        async with ClientSession(read, write) as mcp:
            assert (await mcp.initialize()).serverInfo.name == "mondek"
            tools = await mcp.list_tools()
            assert any(tool.name == "list_cases" for tool in tools.tools)
            result = await mcp.call_tool("list_cases", {})
            assert not result.isError and result.structuredContent is not None


async def initialize_mcp(oauth_http):
    return await oauth_http.post(RESOURCE, json=INIT, headers=HEADERS)


async def envoy_mcp_checks(browser, client, browser_cookies, csrf):
    challenge = await initialize_mcp(client)
    metadata_url = ORIGIN + "/.well-known/oauth-protected-resource/mcp"
    assert challenge.status_code == 401, "Envoy MCP discovery status"
    assert (
        challenge.headers["www-authenticate"]
        == f'Bearer resource_metadata="{metadata_url}"'
    )
    assert (await client.get(metadata_url)).json() == {
        "resource": RESOURCE,
        "authorization_servers": [MCP_ISSUER],
        "scopes_supported": ["openid"],
    }
    for headers in (
        {"Cookie": browser_cookies},
        {"Cookie": browser_cookies, "Authorization": "Bearer invalid"},
        {"X-Mondek-Ingress": "synthetic-client-supplied-hop"},
    ):
        assert (
            await client.post(RESOURCE, json=INIT, headers=HEADERS | headers)
        ).status_code == 401

    storage, _ = await with_oauth(browser, "allowed@example.test", inspect_mcp)
    assert storage.tokens, "delegated MCP authorization code exchange"
    denied_storage, denied = await with_oauth(
        browser, "denied@example.test", initialize_mcp
    )
    assert denied_storage.tokens and denied.status_code == 403, (
        "unapproved MCP identity"
    )
    bearer = {"Authorization": "Bearer " + storage.tokens.access_token}
    for extra in ({}, {"Cookie": browser_cookies}):
        for path in ("/guide", "/api/v1/snapshot", "/mcp/"):
            assert (
                await client.get(ORIGIN + path, headers=bearer | extra)
            ).status_code == 403
        upgrade = {
            "Origin": ORIGIN,
            "Connection": "Upgrade",
            "Upgrade": "websocket",
            "Sec-WebSocket-Version": "13",
            "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
        }
        query = urlencode({"vsn": "2.0.0", "_csrf_token": csrf})
        response = await client.get(
            ORIGIN + "/live/websocket?" + query, headers=bearer | extra | upgrade
        )
        assert response.status_code == 403, "MCP bearer on LiveView"
    response = await client.post(
        RESOURCE, json=INIT, headers=HEADERS | bearer | {"Origin": ORIGIN}
    )
    assert response.status_code == 403, (
        "MCP rejects browser origins after bearer validation"
    )
    response = await client.post(
        RESOURCE,
        json=INIT,
        headers=[
            *HEADERS.items(),
            *bearer.items(),
            ("Authorization", "Bearer invalid"),
        ],
    )
    assert mcp_denied(response), "MCP refuses an ambiguous Authorization header"
    response = await client.post(
        RESOURCE + "?" + urlencode({"access_token": storage.tokens.access_token}),
        json=INIT,
        headers=HEADERS,
    )
    assert response.status_code == 401, "MCP refuses query tokens"
    controller = "http://127.0.0.1:18500/mcp"
    direct = await client.post(controller, json=INIT, headers=HEADERS | bearer)
    assert direct.status_code == 401, "controller refuses the external bearer directly"
    operator_hop = {"X-Mondek-Ingress": os.environ["MONDEK_OPERATOR_INGRESS_TOKEN"]}
    direct = await client.post(controller, json=INIT, headers=HEADERS | operator_hop)
    assert direct.status_code == 403, "controller refuses operator hop on MCP"
    print(
        "MCP: OAuth discovery, PKCE sign-in, read-only list_cases and credential isolation"
    )


async def mcp_checks(browser, client, browser_cookies, csrf):
    unauthenticated = await client.post(RESOURCE, json=INIT, headers=HEADERS)
    assert unauthenticated.status_code == 401, "MCP discovery challenge"
    challenge = unauthenticated.headers["www-authenticate"]
    metadata_url = challenge.split('resource_metadata="')[1].split('"')[0]
    assert metadata_url == ORIGIN + "/.well-known/oauth-protected-resource/mcp"
    metadata = (await client.get(metadata_url)).json()
    assert metadata["resource"] == RESOURCE and metadata["authorization_servers"] == [
        ORIGIN
    ]
    server = (
        await client.get(ORIGIN + "/.well-known/oauth-authorization-server")
    ).json()
    assert (
        server["issuer"] == ORIGIN
        and server["registration_endpoint"] == ORIGIN + "/.pomerium/mcp/register"
    )
    assert server["code_challenge_methods_supported"] == ["S256"]
    for headers in [
        {"Cookie": browser_cookies},
        {"Cookie": browser_cookies, "Authorization": "Bearer invalid"},
    ]:
        response = await client.post(RESOURCE, json=INIT, headers=HEADERS | headers)
        assert mcp_denied(response), f"browser-only MCP request {response.status_code}"
    print("MCP: 401 discovery, same-host metadata, browser-cookie fallback denied")

    storage, _ = await with_oauth(browser, "allowed@example.test", inspect_mcp)
    assert storage.registration and storage.tokens, "DCR and OAuth exchange"
    print(
        "MCP: OAuth dynamic registration, browser sign-in, initialize, list tools, read-only list_cases"
    )

    try:
        _, response = await with_oauth(browser, "denied@example.test", initialize_mcp)
    except AuthorizationDenied:
        pass
    else:
        assert mcp_denied(response), "unapproved OIDC user cannot initialize remote MCP"
    print("MCP: unapproved OIDC user denied")

    bearer = "Bearer " + storage.tokens.access_token
    jwt_headers = {"Authorization": bearer}
    mixed = await client.post(
        RESOURCE, json=INIT, headers=HEADERS | jwt_headers | {"Cookie": browser_cookies}
    )
    assert mcp_denied(mixed), (
        "remote MCP rejects browser credentials alongside a bearer"
    )

    for path in ("/guide", "/api/v1/snapshot", "/live/websocket", "/mcp/"):
        for extra in ({}, {"Cookie": browser_cookies}):
            request_headers = jwt_headers | extra
            url = ORIGIN + path
            if path == "/live/websocket":
                url += "?" + urlencode({"vsn": "2.0.0", "_csrf_token": csrf})
                request_headers |= {
                    "Origin": ORIGIN,
                    "Connection": "Upgrade",
                    "Upgrade": "websocket",
                    "Sec-WebSocket-Version": "13",
                    "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
                }
            response = await client.get(url, headers=request_headers)
            assert operator_denied(response, browser_session=bool(extra)), (
                f"MCP bearer on {path}: {response.status_code}"
            )
    with_origin = await client.post(
        RESOURCE, json=INIT, headers=HEADERS | jwt_headers | {"Origin": ORIGIN}
    )
    assert mcp_denied(with_origin), f"MCP Origin guard {with_origin.status_code}"
    repeated = await client.post(
        RESOURCE,
        json=INIT,
        headers=[
            *HEADERS.items(),
            ("Authorization", bearer),
            ("Authorization", "Bearer invalid"),
        ],
    )
    assert mcp_denied(repeated), f"repeated Authorization {repeated.status_code}"
    print(
        "MCP: operator HTTP and WebSocket denial, Origin and duplicate Authorization rejection"
    )


async def origin_checks():
    remote = os.environ["MONDEK_REMOTE_MCP_INGRESS_TOKEN"]
    operator = os.environ["MONDEK_OPERATOR_INGRESS_TOKEN"]
    origin = "http://127.0.0.1:18500"
    async with httpx.AsyncClient(trust_env=False, timeout=5) as client:

        async def post_mcp(headers):
            return await client.post(
                origin + "/mcp", json=INIT, headers=HEADERS | headers
            )

        proof = {"X-Pomerium-Jwt-Assertion": "invalid-synthetic-assertion"}
        assert (await post_mcp(proof)).status_code == 401
        assert (await post_mcp({"X-Mondek-Ingress": remote})).status_code == 401
        assert (await post_mcp({"X-Mondek-Ingress": remote} | proof)).status_code == 403
        assert (
            await post_mcp({"X-Mondek-Ingress": operator} | proof)
        ).status_code == 403
        assert (
            await client.get(
                origin + "/guide", headers={"X-Mondek-Ingress": remote} | proof
            )
        ).status_code == 403
    print(
        "Controller origin: remote MCP needs both the scoped hop and a verified assertion"
    )


async def main():
    if MODE == "pomerium":
        await origin_checks()
    async with httpx.AsyncClient(verify=CA, trust_env=False, timeout=10) as client:
        async with async_playwright() as playwright:
            browser = await playwright.chromium.launch(
                channel="chrome",
                headless=True,
                args=[
                    "--host-resolver-rules=MAP *.sso.test 127.0.0.1, EXCLUDE localhost",
                    "--ignore-certificate-errors-spki-list=" + certificate_pin(),
                    "--disable-background-networking",
                    "--no-proxy-server",
                ],
            )
            context, cookies, csrf = await browser_checks(browser, client)
            if MODE == "pomerium":
                await mcp_checks(browser, client, cookies, csrf)
            elif ENVOY:
                await envoy_mcp_checks(browser, client, cookies, csrf)
            await context.close()
            await browser.close()


asyncio.run(main())
