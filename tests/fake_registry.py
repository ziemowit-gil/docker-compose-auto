"""Atrapa API rejestru Docker dla testów i pokazu: python3 fake_registry.py PORT"""
import hashlib
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

IMAGES = {"sklep/web": ["1.0", "1.1", "latest"], "raporty": ["2026-12"]}


def digest(name, tag):
    return "sha256:" + hashlib.sha256(f"{name}:{tag}".encode()).hexdigest()


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def handle_any(self):
        if not self.headers.get("Authorization", "").startswith("Basic "):
            return self.reply(401)
        if self.path.startswith("/v2/_catalog"):
            return self.reply(200, json.dumps({"repositories": list(IMAGES)}).encode())
        match = re.match(r"/v2/(.+)/(tags|manifests)/(.+)$", self.path)
        name, kind, reference = match.groups()
        if kind == "tags":
            return self.reply(200, json.dumps({"name": name, "tags": IMAGES[name] or None}).encode())
        if self.command == "DELETE":
            IMAGES[name] = [tag for tag in IMAGES[name] if digest(name, tag) != reference]
            return self.reply(202)
        if reference not in IMAGES.get(name, []):
            return self.reply(404)
        return self.reply(200, b"", [("Docker-Content-Digest", digest(name, reference))])

    do_GET = do_HEAD = do_DELETE = handle_any

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
