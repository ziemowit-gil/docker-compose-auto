"""Testy weryfikacji Cloudflare Access: podpisy robi openssl, więc sprawdzenie jest niezależne."""
import base64
import http.client
import json
import os
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(os.environ["ROOT"])
SERVER = Path(__file__).resolve().parent.parent / "panel" / "server.py"
AUD, TEAM, DOMAIN = "a" * 64, "zespol", "panel.example.com"
failed = False


def check(what, condition, detail=""):
    global failed
    print(f"{'ok   ' if condition else 'BŁĄD '} {what}" + ("" if condition else f"\n      {detail}"))
    failed = failed or not condition


def encode(data):
    return base64.urlsafe_b64encode(data if isinstance(data, bytes) else json.dumps(data).encode()).rstrip(b"=").decode()


def new_key(name, bits=2048):
    path = ROOT / f"{name}.pem"
    subprocess.run(["openssl", "genrsa", "-out", str(path), str(bits)], check=True, capture_output=True)
    out = subprocess.run(["openssl", "rsa", "-in", str(path), "-noout", "-modulus"], check=True, capture_output=True, text=True)
    modulus = bytes.fromhex(out.stdout.strip().split("=")[1])
    return path, {"kid": name, "kty": "RSA", "alg": "RS256", "e": "AQAB", "n": encode(modulus)}


good, good_jwk = new_key("dobry")
other, _ = new_key("obcy")
weak, weak_jwk = new_key("slaby", 1024)
fetches = []


class Certs(BaseHTTPRequestHandler):
    def do_GET(self):
        fetches.append(1)
        body = json.dumps({"keys": [good_jwk, weak_jwk]}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


certs = HTTPServer(("127.0.0.1", 0), Certs)
threading.Thread(target=certs.serve_forever, daemon=True).start()
with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
env = {**os.environ, "PANEL_PORT": str(port), "PANEL_CONF_DIR": str(ROOT / "panel"), "PANEL_DOMAIN": DOMAIN,
       "ACCESS_TEAM": TEAM, "ACCESS_AUD": AUD, "ACCESS_EMAILS": "Ania@example.com,jan@example.com",
       "ACCESS_CERTS_URL": f"http://127.0.0.1:{certs.server_port}/certs"}
server = subprocess.Popen([sys.executable, "-B", str(SERVER)], env=env, stdout=subprocess.DEVNULL)


def token(key=good, kid="dobry", alg="RS256", **changes):
    claims = {"iss": f"https://{TEAM}.cloudflareaccess.com", "aud": [AUD], "email": "ania@example.com",
              "exp": time.time() + 600, "nbf": time.time() - 5, **changes}
    message = f"{encode({'alg': alg, 'kid': kid})}.{encode(claims)}"
    signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(key)], input=message.encode(),
                               check=True, capture_output=True).stdout
    return f"{message}.{encode(signature)}"


def get(host, jwt=None, path="/", **headers):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    if jwt is not None:
        headers["Cf-Access-Jwt-Assertion"] = jwt
    connection.request("GET", path, headers={"Host": host, **headers})
    response = connection.getresponse()
    response.read()
    return response.status


try:
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), 1).close()
            break
        except OSError:
            time.sleep(0.1)
    valid = token()
    check("tunel SSH działa bez Access", get(f"127.0.0.1:{port}") == 200 and get(f"localhost:{port}") == 200)
    check("ważny token wpuszcza", get(DOMAIN, valid) == 200)
    check("wielkość liter w adresie bez znaczenia", get(DOMAIN, token(email="JAN@example.com")) == 200)
    head, body, signature = valid.split(".")
    forged = json.loads(base64.urlsafe_b64decode(body + "=="))
    forged["email"] = "jan@example.com"
    for what, jwt in {
        "brak tokenu": None, "pusty token": "", "śmieci": "a.b.c", "obcy klucz": token(key=other),
        "zmieniona treść": f"{head}.{encode(forged)}.{signature}", "bez podpisu": f"{head}.{body}.",
        "alg none": f"{encode({'alg': 'none', 'kid': 'dobry'})}.{body}.", "alg HS256": token(alg="HS256"),
        "nieznany klucz": token(kid="inny"), "za krótki klucz": token(key=weak, kid="slaby"),
        "inna aplikacja": token(aud=["b" * 64]), "inny zespół": token(iss="https://zly.cloudflareaccess.com"),
        "po terminie": token(exp=time.time() - 1), "z przyszłości": token(nbf=time.time() + 3600),
        "adres spoza listy": token(email="obcy@example.com"), "bez adresu": token(email=""),
    }.items():
        check(f"{what}: odmowa", get(DOMAIN, jwt) == 403)
    check("obcy host: odmowa", get("inny.example.com", valid) == 403)
    check("udawany localhost przez Cloudflare: odmowa", get("127.0.0.1", None, **{"Cf-Ray": "1"}) == 403)
    check("pliki i API też chronione", get(DOMAIN, None, "/app.js") == 403 and get(DOMAIN, None, "/api/setup") == 403)
    check("Access nie zastępuje logowania", get(DOMAIN, valid, "/api/services") == 401)
    check("klucze pobrane raz mimo nieznanych", len(fetches) == 1, fetches)
finally:
    server.terminate()
    server.wait()
sys.exit(failed)
