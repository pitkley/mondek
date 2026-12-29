# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Serve two private webhook paths in the controller's network namespace."""

import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

config = Path("/private/receivers.json")
config.write_text(
    json.dumps(
        {
            "revision": 1,
            "active": ["ops"],
            "destinations": [
                {
                    "id": name,
                    "label": name,
                    "type": "webhook",
                    "url": f"http://127.0.0.1:8080/{name}",
                }
                for name in ("ops", "audit")
            ],
        }
    )
)
config.chmod(0o600)
os.chown(config, 65532, 65532)
calls = []


class Receiver(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps(calls).encode())

    def do_POST(self):
        calls.append(
            [
                self.path,
                json.loads(self.rfile.read(int(self.headers["Content-Length"]))),
            ]
        )
        self.send_response(204)
        self.end_headers()


HTTPServer(("0.0.0.0", 8080), Receiver).serve_forever()
