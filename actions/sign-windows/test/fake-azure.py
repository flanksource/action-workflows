"""Stands in for GitHub's token endpoint, Entra ID and Artifact Signing.

Signs with a certificate made on the spot, which it leaves in the given folder.
  fake-azure.py <folder> <port>
"""

import base64
import json
import pathlib
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

folder, port = pathlib.Path(sys.argv[1]), int(sys.argv[2])
key, certificate = folder / "key.pem", folder / "certificate.cer"
subprocess.run(
    ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3", "-config", "-",
     "-keyout", key, "-out", certificate, "-outform", "DER"],
    check=True, text=True,
    input="[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=Sign Windows Test\n"
          "[ext]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n",
)
signatures = []


def sign(digest):
    return subprocess.run(
        ["openssl", "pkeyutl", "-sign", "-inkey", key, "-pkeyopt", "digest:sha256"],
        input=digest, check=True, capture_output=True,
    ).stdout


class Handler(BaseHTTPRequestHandler):
    def answer(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def allowed(self, token):
        if self.headers["Authorization"].lower() == f"bearer {token}":
            return True
        self.answer(401, {"status": 401, "title": "Unauthorized", "errors": {}})

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/github" and self.allowed("request-token"):
            audience = parse_qs(url.query)["audience"][0]
            self.answer(200, {"value": f"github-token-for-{audience}"})
        elif "/sign/" in url.path and self.allowed("azure-token"):
            self.answer(200, {
                "status": "Succeeded",
                "result": {
                    "signature": base64.b64encode(signatures[int(url.path.split("/")[-1])]).decode(),
                    "signingCertificate": base64.b64encode(base64.b64encode(certificate.read_bytes())).decode(),
                },
            })

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        if self.path == "/test-tenant/oauth2/v2.0/token":
            form = {name: values[0] for name, values in parse_qs(body).items()}
            if (form["client_id"], form["client_assertion"], form["scope"]) == (
                "test-client",
                "github-token-for-api://AzureADTokenExchange",
                "https://codesigning.azure.net/.default",
            ):
                self.answer(200, {"access_token": "azure-token"})
            else:
                self.answer(401, {"error_description": "AADSTS700213: No matching federated identity record found"})
        elif self.path.startswith("/codesigningaccounts/test-account/certificateprofiles/test-profile:sign"):
            if self.allowed("azure-token"):
                signatures.append(sign(base64.b64decode(json.loads(body)["digest"])))
                self.answer(202, {"id": str(len(signatures) - 1), "status": "InProgress"})
        else:
            self.answer(404, {"status": 404, "title": "Not Found", "errors": {}})


HTTPServer(("127.0.0.1", port), Handler).serve_forever()
