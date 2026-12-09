#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A local stand-in for the Central Portal publisher API, for the release dry run.

    fake-central-portal.py <dir>

Serves the two endpoints `./kotlin publish mavenCentral` calls, and the one that publishes a validated deployment,
on 127.0.0.1 and a free port, which it writes to <dir>/port. Each uploaded bundle is saved as <dir>/upload-<n>.zip and
reported VALIDATED, or PUBLISHED for an AUTOMATIC upload, so the publish command finishes as it would against Central.
Publishing a VALIDATED deployment reports PUBLISHING once, then PUBLISHED, and writes <dir>/published-<id>. Point the Toolchain at it with
KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_API_URL=http://127.0.0.1:<port>/api/v1.
"""

import json
import sys
import uuid
from email.parser import BytesParser
from email.policy import HTTP
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
deployments = {}


class Portal(BaseHTTPRequestHandler):
    def do_POST(self):
        url = urlparse(self.path)
        query = parse_qs(url.query)
        if not self.headers.get("Authorization", "").startswith("Bearer "):
            return self.reply(401, "text/plain", "no bearer token")
        if url.path == "/api/v1/publisher/upload":
            body = self.body()
            head = f"Content-Type: {self.headers['Content-Type']}\r\n\r\n".encode()
            parts = BytesParser(policy=HTTP).parsebytes(head + body).iter_parts()
            bundle = next((p for p in parts if p.get_param("name", header="content-disposition") == "bundle"), None)
            if bundle is None:
                return self.reply(400, "text/plain", "no bundle part")
            deployment = str(uuid.uuid4())
            automatic = query.get("publishingType") == ["AUTOMATIC"]
            deployments[deployment] = "PUBLISHED" if automatic else "VALIDATED"
            (out / f"upload-{len(deployments)}.zip").write_bytes(bundle.get_payload(decode=True))
            (out / f"upload-{len(deployments)}.id").write_text(deployment)
            return self.reply(201, "text/plain", deployment)
        if url.path == "/api/v1/publisher/status":
            deployment = query.get("id", [""])[0]
            if deployment not in deployments:
                return self.reply(404, "text/plain", "unknown deployment")
            status = {"deploymentId": deployment, "deploymentName": "dry run",
                      "deploymentState": deployments[deployment], "purls": []}
            if deployments[deployment] == "PUBLISHING":
                deployments[deployment] = "PUBLISHED"
            return self.reply(200, "application/json", json.dumps(status))
        if url.path.startswith("/api/v1/publisher/deployment/"):
            deployment = url.path.rsplit("/", 1)[1]
            if deployments.get(deployment) != "VALIDATED":
                return self.reply(400, "text/plain", f"deployment is {deployments.get(deployment, 'unknown')}")
            deployments[deployment] = "PUBLISHING"
            (out / f"published-{deployment}").write_text("")
            return self.reply(204, "text/plain", "")
        return self.reply(404, "text/plain", "not a publisher endpoint")

    # The Toolchain streams the bundle chunked, without a Content-Length.
    def body(self):
        if "chunked" not in self.headers.get("Transfer-Encoding", ""):
            return self.rfile.read(int(self.headers.get("Content-Length", "0")))
        data = bytearray()
        while True:
            size = int(self.rfile.readline().split(b";")[0].strip(), 16)
            if size == 0:
                while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                    pass
                return bytes(data)
            data += self.rfile.read(size)
            self.rfile.readline()

    def reply(self, code, kind, text):
        data = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


server = HTTPServer(("127.0.0.1", 0), Portal)
(out / "port").write_text(str(server.server_address[1]))
server.serve_forever()
