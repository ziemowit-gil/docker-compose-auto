"""Testy API panelu na atrapach. Uruchamia je tests/run.sh: panel_test.py services|operations|account."""
import base64
import hashlib
import hmac
import http.client
import json
import os
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(os.environ["ROOT"])
SERVER = Path(__file__).resolve().parent.parent / "panel" / "server.py"
OPT = ROOT / "opt"
failed = False


def check(what, condition, detail=""):
    global failed
    print(f"{'ok   ' if condition else 'BŁĄD '} {what}" + ("" if condition else f"\n      {detail}"))
    failed = failed or not condition


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def totp(secret, shift=0):
    """Niezależna implementacja RFC 6238 do porównania z panelem."""
    digest = hmac.new(base64.b32decode(secret), struct.pack(">Q", int(time.time()) // 30 + shift), hashlib.sha1).digest()
    start = digest[19] & 15
    return str((int.from_bytes(digest[start:start + 4], "big") & 0x7FFFFFFF) % 10**6).zfill(6)


port, registry_port = free_port(), free_port()
fake = subprocess.Popen([sys.executable, "-B", str(Path(__file__).with_name("fake_registry.py")), str(registry_port)])
server = subprocess.Popen([sys.executable, "-B", str(SERVER)], stdout=subprocess.DEVNULL,
                          env={**os.environ, "PANEL_PORT": str(port), "PANEL_REGISTRY_URL": f"http://127.0.0.1:{registry_port}"})
cookie = ""


def call(method, path, body=None):
    global cookie
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    connection.request(method, "/api/" + path, json.dumps(body or {}), {"X-Docker-Panel": "1", "Cookie": cookie})
    response = connection.getresponse()
    cookie = (response.getheader("Set-Cookie") or cookie).split(";")[0]
    return response.status, json.loads(response.read())


try:
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), 1).close()
            break
        except OSError:
            time.sleep(0.1)

    web = {"name": "blog", "image": "ghost:5", "mode": "subdomain", "domain": "blog.example.com", "port": "2368"}
    check("tworzenie bez logowania odrzucone", call("POST", "services", web)[0] == 401)
    token = (ROOT / "panel" / "token").read_text().strip()
    result = call("POST", "setup", {"token": token, "username": "test", "password": "haslo-testowe-123"})
    check("konto", result[0] == 200, result)

    if sys.argv[1] == "services":
        result = call("POST", "services", {**web, "volumes": ["content:/var/lib/ghost/content"], "env": "A=1\nB='x y'",
                                           "cloudflare": True, "group": "strona"})
        check("tworzenie w trybie domeny", result[0] == 200 and result[1]["healthy"], result)
        check("zmienne zapisane", (OPT / "blog/.env").read_text() == "A=1\nB='x y'\n")
        check("wolumen", (OPT / "blog/content").is_dir())
        check("grupa i Cloudflare", "GROUP=strona\n" in (OPT / "blog/.service.conf").read_text()
              and "CLOUDFLARE=1\n" in (OPT / "blog/.service.conf").read_text())
        check("istniejąca nazwa odrzucona", call("POST", "services", {**web, "image": "nginx"})[0] == 409)
        check("istniejąca usługa bez zmian", "IMAGE=ghost:5\n" in (OPT / "blog/.service.conf").read_text())

        database = {"name": "db", "image": "postgres:16", "mode": "port", "externalPort": "5432", "port": "5432"}
        result = call("POST", "services", database)
        check("tworzenie w trybie portu", result[0] == 200, result)
        for what, change in {
            "zła nazwa": {"name": "../x"}, "brak obrazu": {"image": " "}, "opcja zamiast obrazu": {"image": "--remove"},
            "zły tryb": {"mode": "x"}, "zły wolumen": {"volumes": ["a:/x/../y"]}, "zajęty port": {},
            "zła lista wolumenów": {"volumes": "a:/x"}, "port jako liczba": {"externalPort": 5433},
        }.items():
            result = call("POST", "services", {**database, "name": "nowa", **change})
            check(f"{what} odrzucone", result[0] in (400, 422), result)
        check("po odrzuceniu nic nie zostało", not (OPT / "nowa").exists())

        check("usunięcie bez potwierdzenia odrzucone", call("POST", "services/blog/remove", {"deleteData": True})[0] == 400)
        check("usługa nadal istnieje", (OPT / "blog/.service.conf").is_file())
        result = call("POST", "services/blog/remove", {"confirm": "blog"})
        check("usunięcie domyślnie zostawia dane", result[0] == 200 and (OPT / "blog/content").is_dir()
              and not (OPT / "blog/.service.conf").exists(), result)
        result = call("POST", "services", {**web, "volumes": ["content:/var/lib/ghost/content"]})
        check("ponowne utworzenie na zachowanych danych", result[0] == 200, result)
        result = call("POST", "services/blog/remove", {"confirm": "blog", "deleteData": True})
        check("usunięcie z danymi", result[0] == 200 and not (OPT / "blog").exists(), result)
        names = [service["name"] for service in call("GET", "services")[1]["services"]]
        check("lista po usunięciu", names == ["db"], names)

        call("POST", "services", {**web, "autoVolumes": True})
        check("wolumeny z obrazu po zaznaczeniu", (OPT / "blog/content").is_dir())
        before = call("GET", "services/blog/volumes")[1]["volumes"]
        result = call("POST", "services/blog/volumes", {"previous": before, "volumes": [*before, "media:/srv/media:ro"]})
        check("dodanie wolumenu", result[0] == 200 and (OPT / "blog/media").is_dir(), result)
        check("nieaktualna lista odrzucona", call("POST", "services/blog/volumes", {"previous": before, "volumes": []})[0] == 409)
        now = call("GET", "services/blog/volumes")[1]
        check("compose w podglądzie", "./media:/srv/media:ro" in now["compose"])
        result = call("POST", "services/blog/volumes", {"previous": now["volumes"], "volumes": before})
        check("odpięcie wolumenu", result[0] == 200 and (OPT / "blog/media").is_dir(), result)

        result = call("POST", "links", {"first": "blog", "second": "db"})
        check("powiązanie", result[0] == 200 and call("GET", "services")[1]["services"][0]["links"] == ["db"], result)
        check("sieć powiązania ukryta na liście", all(not network["name"].startswith("lnk_")
                                                       for network in call("GET", "networks")[1]["networks"]))
        check("złe powiązanie", call("POST", "links", {"first": "blog", "second": "--x"})[0] == 400)
        check("usunięcie powiązania", call("POST", "links/remove", {"first": "blog", "second": "db"})[0] == 200)

        internal = {"name": "baza", "image": "postgres:16", "mode": "internal"}
        check("usługa wewnętrzna", call("POST", "services", internal)[0] == 200)
        listed = {service["name"]: service for service in call("GET", "services")[1]["services"]}
        check("adres WWW po HTTP", listed["blog"]["url"] == "http://blog.example.com/", listed["blog"])
        check("bez adresu WWW dla bazy", listed["baza"]["url"] == "")
        check("zmiana na port", call("POST", "services/baza/ports", {"mode": "port", "externalPort": 5444, "port": 5432})[0] == 200)
        check("powrót na wewnętrzną", call("POST", "services/baza/ports", {"mode": "internal"})[0] == 200)

    elif sys.argv[1] == "operations":
        call("POST", "services", {**web, "volumes": ["content:/var/lib/ghost/content"]})
        check("włączenie Cloudflare", call("POST", "services/blog/cloudflare", {"enabled": True})[0] == 200)
        check("adres WWW po HTTPS", [s["url"] for s in call("GET", "services")[1]["services"] if s["name"] == "blog"]
              == ["https://blog.example.com/"])
        result = call("GET", "cloudflare")[1]
        check("stan Cloudflare", result == {"accounts": [], "tunnelSupported": True, "tunnelToken": False,
                                            "tunnelEnabled": False, "tunnelRunning": False}, result)
        cloud = ROOT / "cf.d"
        cloud.mkdir(exist_ok=True)
        (cloud / "prywatne.token").write_text("ja@example.com:" + "a" * 37)
        (cloud / "prywatne.domains").write_text("example.net, example.org\n")
        result = call("GET", "cloudflare")
        check("konta z domenami, bez sekretów", result[1]["accounts"] == [
            {"name": "prywatne", "globalKey": True, "domains": ["example.net", "example.org"]}]
            and "aaaa" not in json.dumps(result), result)
        key = {"account": "nowe", "token": "b" * 37, "email": "ja@example.com"}
        check("klucz globalny bez zgody odrzucony", call("POST", "cloudflare/token", key)[0] == 400)
        check("klucz globalny bez e-maila odrzucony",
              call("POST", "cloudflare/token", {**key, "email": "", "acceptGlobalKey": True})[0] == 400)
        check("zła nazwa konta", call("POST", "cloudflare/token", {"account": "../x", "token": "t" * 30})[0] == 400)
        check("złe konto przy tworzeniu", call("POST", "services", {**web, "name": "inny", "domain": "x.example.net",
                                                                    "cloudflare": True, "cfAccount": "--x"})[0] == 400)
        for path in cloud.iterdir():
            path.unlink()
        tunnel = base64.b64encode(json.dumps({"a": "a" * 32, "t": "b" * 32, "s": "sekret"}).encode()).decode()
        check("zły token tunelu", call("POST", "cloudflare/tunnel-token", {"token": "abc"})[0] == 422)
        check("token tunelu", call("POST", "cloudflare/tunnel-token", {"token": tunnel})[0] == 200)
        check("włączenie tunelu", call("POST", "cloudflare/tunnel", {"enabled": True})[0] == 200)
        result = call("GET", "cloudflare")
        check("tunel działa", result[1]["tunnelRunning"] and tunnel not in json.dumps(result), result)
        check("wyłączenie tunelu", call("POST", "cloudflare/tunnel", {"enabled": False})[0] == 200)

        (OPT / "blog/content/wpis").write_text("stary")
        result = call("POST", "services/blog/backup")
        check("kopia", result[0] == 200, result)
        backup = next(item for item in call("GET", "backups")[1]["services"] if item["name"] == "blog")["items"][0]
        (OPT / "blog/content/wpis").write_text("nowy")
        restore = {"service": "blog", "id": backup["id"]}
        check("przywracanie bez potwierdzenia odrzucone", call("POST", "backups/restore", restore)[0] == 400)
        check("zła kopia odrzucona", call("POST", "backups/restore", {**restore, "id": "../x", "confirm": "blog"})[0] == 400)
        result = call("POST", "backups/restore", {**restore, "confirm": "blog"})
        check("przywrócenie", result[0] == 200 and (OPT / "blog/content/wpis").read_text() == "stary", result)

        (ROOT / "state/image-id").write_text("sha-2")
        result = call("POST", "services/blog/update", {"image": "ghost:6", "backup": True})
        check("aktualizacja", result[0] == 200, result)
        blog = next(s for s in call("GET", "services")[1]["services"] if s["name"] == "blog")
        check("nowy obraz i poprzedni w pamięci", (blog["image"], blog["previousImage"]) == ("ghost:6", "ghost:5"), blog)
        check("powrót", call("POST", "services/blog/rollback")[0] == 200)
        check("oznaczona poprzednia wersja", next(s for s in call("GET", "services")[1]["services"] if s["name"] == "blog")["pinned"])

        result = call("POST", "services/blog/limits", {"memory": 512, "cpus": 1.5})
        check("limity", result[0] == 200, result)
        blog = next(s for s in call("GET", "services")[1]["services"] if s["name"] == "blog")
        check("limity na liście", (blog["memory"], blog["cpus"]) == (512, "1.50"), blog)
        check("za mały limit odrzucony", call("POST", "services/blog/limits", {"memory": 5, "cpus": None})[0] == 400)
        result = call("GET", "usage")[1]
        check("zużycie", result["services"]["blog"] == {"cpu": "1.25%", "memory": int(48.5 * 1024**2)}
              and result["host"]["disk"]["total"] > 0, result)

        check("alerty wyłączone", call("GET", "notifications")[1] == {"webhook": None, "email": None, "problems": []})
        secret = "https://ntfy.example.com/tajny-temat"
        check("webhook", call("POST", "notifications", {"webhook": {"type": "ntfy", "url": secret}})[0] == 200)
        mail = {"host": "smtp.example.com", "port": "587", "security": "starttls", "user": "u", "password": "tajne-haslo",
                "from": "a@example.com", "to": "b@example.com"}
        check("e-mail", call("POST", "notifications", {"email": mail})[0] == 200)
        result = call("GET", "notifications")[1]
        check("bez sekretów w odpowiedzi", result["webhook"] == {"type": "ntfy", "host": "ntfy.example.com"}
              and "tajn" not in json.dumps(result), result)
        check("puste hasło zostawia stare", call("POST", "notifications", {"email": {**mail, "password": ""}})[0] == 200
              and "tajne-haslo" in (ROOT / "notify.json").read_text())
        check("wyłączenie alertów", call("POST", "notifications", {"webhook": None, "email": None})[0] == 200
              and not (ROOT / "notify.json").exists())

        state = ROOT / "state"
        for name, status in (("crm", "running"), ("crm-db", "running"), ("crm-migrate", "exited"), ("office", "running")):
            (state / "containers" / name).write_text(status)
            if name != "office":
                (state / f"project-{name}").write_text("crm")
        (state / "policy-crm-migrate").write_text("no")
        found = call("GET", "stacks")[1]
        check("znalezione zestawy", [item["name"] for item in found["found"]] == ["crm", "office"] and not found["adopted"], found)
        check("dodanie zestawu", call("POST", "stacks/crm/adopt", {"url": "https://crm.example.com"})[0] == 200)
        check("zły adres", call("POST", "stacks/office/adopt", {"url": "javascript:x"})[0] == 422)
        crm = call("GET", "stacks")[1]["adopted"][0]
        check("migracja nie liczy się do stanu", (crm["running"], crm["total"], crm["url"]) == (2, 2, "https://crm.example.com"), crm)
        check("logi zestawu", "log z crm-db" in call("GET", "stacks/crm/logs")[1]["text"])
        check("logi nieznanego zestawu", call("GET", "stacks/office/logs")[0] == 404)
        check("zatrzymanie", call("POST", "stacks/crm/stop")[0] == 200 and call("GET", "stacks")[1]["adopted"][0]["running"] == 0)
        check("start", call("POST", "stacks/crm/start")[1]["healthy"])
        check("ukrycie", call("POST", "stacks/crm/unadopt")[0] == 200 and not call("GET", "stacks")[1]["adopted"])

        check("konta", call("GET", "docker-users")[1]["users"] == [{"name": "ania", "member": False}, {"name": "jan", "member": False}])
        check("dostęp bez potwierdzenia odrzucony", call("POST", "docker-users", {"name": "ania", "member": True})[0] == 400)
        check("dostęp", call("POST", "docker-users", {"name": "ania", "member": True, "confirm": "ania"})[0] == 200)
        check("odebranie dostępu", call("POST", "docker-users", {"name": "ania", "member": False})[0] == 200)
    else:
        check("brak rejestru", call("GET", "registry")[1] == {"configured": False})
        result = call("POST", "registry", {"domain": "registry.example.com"})
        check("uruchomienie rejestru", result[0] == 200, result)
        credentials = (OPT / "registry/.credentials")
        check("hasło rejestru chronione", credentials.stat().st_mode & 0o777 == 0o600)
        check("w htpasswd tylko skrót", (OPT / "registry/auth/htpasswd").read_text().startswith("docker:$2y$"))
        before = credentials.read_text()
        check("ponowienie zachowuje hasło", call("POST", "registry", {"domain": "registry.example.com"})[0] == 200
              and credentials.read_text() == before)
        check("hasło widoczne w panelu", call("GET", "registry/credentials")[1]["password"] in before)
        result = call("GET", "registry")[1]
        check("lista obrazów", result["repositories"][0] == {"name": "sklep/web", "tags": ["1.0", "1.1", "latest"]}, result)
        check("usunięcie obrazu", call("POST", "registry/delete", {"repository": "sklep/web", "tag": "1.0"})[0] == 200)
        check("obraz zniknął", call("GET", "registry")[1]["repositories"][0]["tags"] == ["1.1", "latest"])
        check("nieistniejący obraz", call("POST", "registry/delete", {"repository": "sklep/web", "tag": "9"})[0] == 404)
        check("zła nazwa obrazu", call("POST", "registry/delete", {"repository": "../x", "tag": "1"})[0] == 400)
        check("czyszczenie", call("POST", "registry/gc")[0] == 200)

        login = {"username": "test", "password": "haslo-testowe-123"}
        first = cookie
        call("POST", "login", login)
        check("2FA: złe hasło", call("POST", "account/2fa/start", {"password": "x"})[0] == 403)
        secret = call("POST", "account/2fa/start", {"password": login["password"]})[1]["secret"]
        check("2FA: zły kod", call("POST", "account/2fa/enable", {"code": "000000"})[0] == 403)
        used = totp(secret)
        result = call("POST", "account/2fa/enable", {"code": used})
        check("2FA włączone", result[0] == 200 and len(result[1]["recovery"]) == 8, result)
        recovery = result[1]["recovery"]
        current, cookie = cookie, first
        check("inne sesje zakończone", call("GET", "account")[0] == 401)
        check("samo hasło nie wystarcza", call("POST", "login", login)[1] == {"codeRequired": True}
              and call("GET", "account")[0] == 401)
        check("zużyty kod odrzucony", call("POST", "login", {**login, "code": used})[0] == 401)
        check("kod zapasowy", call("POST", "login", {**login, "code": recovery[0].upper()})[0] == 200)
        check("kod zapasowy działa raz", call("POST", "login", {**login, "code": recovery[0]})[0] == 401)
        check("kolejny kod z aplikacji", call("POST", "login", {**login, "code": totp(secret, 1)})[0] == 200)
        account = json.loads((ROOT / "panel" / "account.json").read_text())
        check("kody zapasowe tylko jako skróty", recovery[1].replace("-", "") not in json.dumps(account)
              and len(account["totp"]["recovery"]) == 7)
        check("wyłączenie bez kodu odrzucone", call("POST", "account/2fa/disable", {"password": login["password"]})[0] == 403)
        check("reset 2FA na serwerze", subprocess.run([sys.executable, "-B", str(SERVER), "--reset-2fa"],
                                                     stdout=subprocess.DEVNULL).returncode == 0)
        check("po resecie wystarcza hasło", call("POST", "login", login)[0] == 200 and call("GET", "account")[0] == 200)
finally:
    fake.terminate()
    server.terminate()
    server.wait()
sys.exit(failed)
