"""Atrapa API Cloudflare: fake_cloudflare.py PLIK_STANU PLIK_PORTU"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

records = {"r0": {"id": "r0", "type": "A", "content": "198.51.100.1", "name": "zajeta.example.com", "proxied": False}}
ingress = [{"hostname": "cudza.example.com", "service": "http://localhost:1"}, {"service": "http_status:404"}]
counter = 0
FIRST, SECOND = "%032d" % 7, "%032d" % 8
ZONES = {"dobry-token": [("z1", "example.com", FIRST)], "dobry-token-o-pelnej-dlugosci": [("z1", "example.com", FIRST)],
         "drugi-token-o-pelnej-dlugosci": [("z2", "example.net", SECOND), ("z3", "example.org", SECOND)]}


def dump():
    lines = [f"{r['type']} {r['content']} {r['name']} {r['proxied']} {r.get('comment', '')}" for r in records.values()]
    routes = " ".join(rule.get("hostname", "*") for rule in ingress)
    with open(sys.argv[1], "w", encoding="utf-8") as file:
        json.dump({"records": lines, "routes": routes}, file, indent=1)


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, result, raw=None):
        body = raw or json.dumps({"success": status < 400, "result": result,
                                  "errors": [] if status < 400 else [{"message": "Invalid"}]}).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        global counter, ingress
        url = urlparse(self.path)
        query = parse_qs(url.query)
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"null")
        if url.path == "/trace":
            return self.reply(200, None, b"fl=1\nip=203.0.113.9\nts=1\n")
        zones = ZONES.get(self.headers.get("Authorization", "").replace("Bearer ", ""))
        if (self.headers.get("X-Auth-Email"), self.headers.get("X-Auth-Key")) == ("ja@example.com", "a" * 37):
            zones = [("z2", "example.net", SECOND)]
        if zones is None or (url.path.startswith("/zones/") and url.path.split("/")[2] not in [zone[0] for zone in zones]):
            return self.reply(403, None)
        if url.path == "/zones":
            return self.reply(200, [{"id": i, "name": n, "account": {"id": a}} for i, n, a in zones
                                    if "name" not in query or query["name"] == [n]])
        if url.path.endswith("/configurations"):
            if self.command == "PUT":
                ingress = body["config"]["ingress"]
                dump()
            return self.reply(200, {"config": {"ingress": ingress}})
        if url.path.endswith("/batch"):
            for item in body["deletes"]:
                del records[item["id"]]
            for item in body["posts"]:
                counter += 1
                records[f"b{counter}"] = {**item, "id": f"b{counter}"}
            dump()
            return self.reply(200, {})
        identifier = url.path.rsplit("/", 1)[1]
        if self.command == "GET":
            return self.reply(200, [r for r in records.values() if r["name"] == query["name"][0]])
        if self.command == "POST":
            counter += 1
            identifier = f"r{counter}"
        if self.command == "DELETE":
            del records[identifier]
        else:
            records[identifier] = {**body, "id": identifier}
        dump()
        return self.reply(200, {"id": identifier})

    do_GET = do_POST = do_PUT = do_DELETE = handle_any

    def log_message(self, *args):
        pass


dump()
server = HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[2], "w", encoding="utf-8") as port_file:
    port_file.write(str(server.server_port))
server.serve_forever()
