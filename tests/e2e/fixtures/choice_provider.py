# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Loopback-only advisor in the disposable receiver container."""

import json
import os
import ssl
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

profile = Path("/private/advisor.json")
profile.write_text(
    json.dumps(
        {
            "id": "advisor",
            "url": "https://localhost:8443/choose",
            "bearer_token": "fixture-only",
            "timeout_ms": 1900,
            "reasons": ["maintenance_expected"],
            "inputs": ["menu", "health"],
            "audiences": {"ops": ["menu", "health"]},
            "roles": [
                {
                    "recipient": "ops",
                    "destination": "ops",
                    "urgency": "immediate",
                    "role": "page_owner",
                }
            ],
            "context": {},
        }
    )
)
profile.chmod(0o600)
os.chown(profile, 65532, 65532)


class Advisor(BaseHTTPRequestHandler):
    def do_POST(self):
        with open("/tmp/requests", "a") as log:
            print(self.headers["Idempotency-Key"], file=log)
        assert (
            self.path == "/choose"
            and self.headers["Authorization"] == "Bearer fixture-only"
        )
        message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert set(message) == {
            "version",
            "purpose",
            "request_id",
            "expires_at",
            "facts",
            "fallback",
            "outcomes",
            "reason_codes",
        }
        assert message["version"] == 1 and message["reason_codes"] == [
            "maintenance_expected"
        ]
        assert message["purpose"] == "notification" and message["facts"] == {
            "health": "CRIT"
        }
        assert self.headers["Idempotency-Key"] == message["request_id"]
        page, silent = message["outcomes"]
        assert set(page) == set(silent) == {"handle", "send", "omit"}
        assert page["send"] == ["page_owner"] and not page["omit"]
        assert page["handle"] == message["fallback"] and not silent["send"]
        assert silent["omit"] == [{"action": "page_owner", "until": "material_change"}]
        reply = json.dumps(
            dict(
                version=1,
                request_id=message["request_id"],
                choice=silent["handle"],
                reason="maintenance_expected",
            )
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)


server = HTTPServer(("127.0.0.1", 8443), Advisor)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/tls/server.pem", "/tls/server.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
