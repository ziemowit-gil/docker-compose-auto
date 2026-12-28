#!/usr/bin/env python3
"""Panel WWW dla docker-service. Tylko biblioteka standardowa, Python 3.8+.

Zmiany wykonuje wyłącznie przez skrypt docker-service, więc walidacja,
blokada i przywracanie poprzedniego stanu działają tak samo jak w terminalu.
"""
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.cookies import CookieError, SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from access import Access, AccessDenied  # noqa: E402

BASE_DIR = Path(os.environ.get("BASE_DIR", "/opt"))
SCRIPT = os.environ.get("DOCKER_SERVICE_BIN", "/usr/local/sbin/docker-service")
CONF_DIR = Path(os.environ.get("PANEL_CONF_DIR", "/etc/docker-panel"))
TOKEN_FILE = CONF_DIR / "token"
ACCOUNT_FILE = CONF_DIR / "account.json"
PROXY_NETWORK = os.environ.get("DOCKER_NETWORK", "haproxy_net")
HOST = os.environ.get("PANEL_HOST", "127.0.0.1")
PORT = int(os.environ.get("PANEL_PORT", "9180"))
# Wejście przez tunel Cloudflare; ustawia je docker-service --panel-tunnel.
DOMAIN = os.environ.get("PANEL_DOMAIN", "").lower()
LOCAL_HOSTS = {"127.0.0.1", "localhost", HOST}

STATIC_DIR = Path(__file__).resolve().parent / "static"
STATIC = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/qr.js": ("qr.js", "text/javascript; charset=utf-8"),
    "/logo.svg": ("logo.svg", "image/svg+xml"),
    "/style.css": ("style.css", "text/css; charset=utf-8"),
}
SESSION_TTL = 8 * 3600
MAX_BODY = 256 * 1024
MAX_FAILURES = 5
LOCKOUT_SECONDS = 60
EXIT_NOT_RUNNING = 3
EXIT_NO_CERT = 4
EXIT_NO_DNS = 5
EXIT_NO_REMOTE = 6
PARTIAL_CODES = (EXIT_NO_CERT, EXIT_NO_DNS, EXIT_NO_REMOTE)
HASH_ITERATIONS = 600_000
MIN_PASSWORD = 12
REGISTRY_URL = os.environ.get("PANEL_REGISTRY_URL", "")  # tylko do testów
MAX_REPOSITORIES = 200
TOTP_STEP = 30
BACKUP_TIMEOUT = 4 * 3600
CREATE_TIMEOUT = 1800  # pierwsze pobranie dużego obrazu

NAME = r"[a-z0-9][a-z0-9_-]{1,62}"
NAME_RE = re.compile(rf"{NAME}\Z")
NETWORK_RE = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*\Z")
USERNAME_RE = re.compile(r"[A-Za-z0-9._@-]{2,64}\Z")
SUBNET_RE = re.compile(r"[0-9./]{9,18}\Z")
ROUTE = re.compile(rf"/api/services/({NAME})/(env|logs|start|stop|restart|network|ports|remove|volumes|backup|update|rollback|cloudflare|limits)\Z")
REPOSITORY_RE = re.compile(r"[a-z0-9]+(?:[._/-]+[a-z0-9]+)*\Z")
TAG_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\Z")
DOMAIN_RE = re.compile(r"[A-Za-z0-9.-]{3,253}\Z")
GLOBAL_KEY_RE = re.compile(r"[0-9a-f]{37}\Z")
EMAIL_RE = re.compile(r"[^@\s:]+@[^@\s:]+\.[^@\s:]+\Z")
CF_ACCOUNT_RE = re.compile(r"(?!auto\Z)[a-z0-9][a-z0-9-]{0,30}\Z")
ACCOUNT_RE = re.compile(r"[a-z_][a-z0-9_.-]{0,31}\Z")
BACKUP_RE = re.compile(r"\d{8}-\d{6}\Z")
STACK_ROUTE = re.compile(rf"/api/stacks/({NAME})/(logs|start|stop|restart|adopt|unadopt)\Z")
NETWORK_ROUTE = re.compile(rf"/api/networks/({NAME})/remove\Z")

sessions = {}
pending_totp = {}
login_state = {"failures": 0, "locked_until": 0.0}
state_lock = threading.Lock()
account_lock = threading.RLock()


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


def write_private(path, text):
    """Tworzy plik 600; kończy się błędem, jeśli już istnieje."""
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as file:
        file.write(text)


def create_token():
    CONF_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    write_private(TOKEN_FILE, secrets.token_urlsafe(32) + "\n")


def hash_password(password, salt, iterations):
    return hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), iterations).hex()


def read_account():
    try:
        return json.loads(ACCOUNT_FILE.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None


def save_account(account):
    temporary = ACCOUNT_FILE.with_name(".account.tmp")
    temporary.unlink(missing_ok=True)
    write_private(temporary, json.dumps(account))
    os.replace(temporary, ACCOUNT_FILE)


def password_matches(account, password):
    return same(hash_password(str(password), account["salt"], account["iterations"]), account["hash"])


def totp_code(secret, counter):
    digest = hmac.new(base64.b32decode(secret), struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = digest[-1] & 15
    return f"{(struct.unpack('>I', digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 1_000_000:06d}"


def totp_counter(secret, code, last=0):
    """Zwraca numer okna pasującego kodu albo None. Tego samego kodu nie da się użyć dwa razy."""
    now = int(time.time()) // TOTP_STEP
    for counter in (now, now - 1, now + 1):
        if counter > last and same(totp_code(secret, counter), code):
            return counter
    return None


def recovery_hash(code):
    return hashlib.sha256(re.sub(r"[^0-9a-f]", "", code.lower()).encode()).hexdigest()


def use_second_factor(code):
    """Sprawdza kod z aplikacji albo jednorazowy kod zapasowy i zapisuje jego zużycie."""
    code = re.sub(r"\s", "", str(code))
    with account_lock:
        account = read_account()
        totp = account.get("totp") if account else None
        if not totp:
            return False
        counter = totp_counter(totp["secret"], code, totp["last"])
        if counter is not None:
            totp["last"] = counter
        elif recovery_hash(code) in totp["recovery"]:
            totp["recovery"].remove(recovery_hash(code))
        else:
            return False
        save_account(account)
        return True


def same(left, right):
    return hmac.compare_digest(str(left).encode(), str(right).encode())


def run(args, stdin=None, timeout=600):
    try:
        process = subprocess.Popen(
            args, stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            encoding="utf-8", errors="replace", start_new_session=True,
        )
    except FileNotFoundError:
        raise ApiError(500, f"Brak programu: {args[0]}") from None
    try:
        output, _ = process.communicate(stdin, timeout=timeout)
    except subprocess.TimeoutExpired:
        # SIGTERM zamiast SIGKILL, żeby skrypt zdążył przywrócić poprzedni stan.
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.communicate(timeout=120)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
        raise ApiError(504, "Operacja trwała zbyt długo i została przerwana.") from None
    return subprocess.CompletedProcess(args, process.returncode, output)


def read_meta(path):
    meta = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, sep, value = line.partition("=")
        if sep:
            meta.setdefault(key, value)
    return meta


CONFIG_KEYS = {
    "PROXY": "haproxy",
    "HAPROXY_RUNTIME": "host", "HAPROXY_TLS_CERT": "", "HAPROXY_CERT_DIR": "", "HTTP_PORT": "80", "HTTPS_PORT": "443",
    "SERVICE_BACKUP_DIR": "/var/backups/docker-service-data", "SERVICE_BACKUP_REMOTE": "",
    "CLOUDFLARE_TOKEN_FILE": "/etc/docker-service-cloudflare.token",
    "CLOUDFLARE_ACCOUNTS_DIR": "/etc/docker-service-cloudflare.d", "HAPROXY_COMPOSE_DIR": "/opt/haproxy",
    "STACKS_DIR": "/etc/docker-service-stacks.d",
    "NOTIFY_FILE": "/etc/docker-service-notify.json", "STATE_DIR": "/var/lib/docker-service/state",
}
config_cache = {"stamp": None, "values": {}}


def settings():
    """Ustawienia skryptu. Plik jest w składni Basha, więc odczytuje go Bash, ale tylko po zmianie."""
    path = os.environ.get("DOCKER_SERVICE_CONF", "/etc/docker-service.conf")
    stamp = os.stat(path).st_mtime_ns if os.path.isfile(path) else 0
    if config_cache["stamp"] != stamp:
        values = {key: os.environ.get(key) or default for key, default in CONFIG_KEYS.items()}
        if stamp:
            script = 'source "$1" >/dev/null 2>&1; shift; for k in "$@"; do printf "%s=%s\\0" "$k" "${!k-}"; done'
            output = run(["bash", "-c", script, "bash", path, *CONFIG_KEYS], timeout=10).stdout
            for item in output.split("\0"):
                key, _, value = item.partition("=")
                if key in values and value:
                    values[key] = value
        if values["PROXY"] == "nginx" and not values["HAPROXY_CERT_DIR"]:
            values["HAPROXY_CERT_DIR"] = "/etc/docker-service-certs"
        config_cache.update(stamp=stamp, values=values)
    return config_cache["values"]


def memory_megabytes(limit):
    if not limit:
        return None
    return int(limit[:-1]) * (1024 if limit.endswith("g") else 1)


SIZE_UNITS = {"B": 1, "kB": 1000, "KB": 1000, "MB": 1000**2, "GB": 1000**3, "KiB": 1024, "MiB": 1024**2, "GiB": 1024**3, "TiB": 1024**4}


def parse_size(text):
    match = re.match(r"([\d.]+)\s*([A-Za-z]+)\Z", text.strip())
    return int(float(match.group(1)) * SIZE_UNITS.get(match.group(2), 0)) if match else 0


def host_memory():
    try:
        rows = dict(line.split(":", 1) for line in Path("/proc/meminfo").read_text(encoding="ascii").splitlines())
        total, free = (int(rows[key].split()[0]) * 1024 for key in ("MemTotal", "MemAvailable"))
    except (OSError, KeyError, ValueError):
        return None
    return {"used": total - free, "total": total}


def usage():
    result = run(["docker", "stats", "--no-stream", "--format", "{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}"], timeout=30)
    if result.returncode != 0:
        raise ApiError(502, "Docker nie odpowiada.")
    services, containers = {}, {}
    for line in result.stdout.splitlines():
        row = line.split("\t")
        if len(row) == 3:
            containers[row[0]] = {"cpu": float(re.sub(r"[^\d.]", "", row[1]) or 0), "memory": parse_size(row[2].split("/")[0])}
        if len(row) == 3 and (BASE_DIR / row[0] / ".service.conf").is_file():
            services[row[0]] = {"cpu": row[1], "memory": parse_size(row[2].split("/")[0])}
    disk = shutil.disk_usage(BASE_DIR)
    return {"services": services, "containers": containers, "host": {"memory": host_memory(), "disk": {"used": disk.used, "total": disk.total}}}


def service_url(meta):
    """Adres strony albo pusty tekst, gdy usługa nie ma domeny."""
    domain = meta.get("FQDN", "")
    if meta.get("MODE") != "subdomain" or not domain:
        return ""
    if meta.get("CLOUDFLARE") == "1":
        return f"https://{domain}/"
    config = settings()
    if config["HAPROXY_CERT_DIR"]:
        secure = os.path.isfile(os.path.join(config["HAPROXY_CERT_DIR"], f"{domain}.pem"))
    else:
        secure = bool(config["HAPROXY_TLS_CERT"])
    scheme, port, default = ("https", config["HTTPS_PORT"], "443") if secure else ("http", config["HTTP_PORT"], "80")
    return f"{scheme}://{domain}{'' if port == default else ':' + port}/"


def service_dir(name):
    path = BASE_DIR / name
    if not (path / ".service.conf").is_file():
        raise ApiError(404, "Nie ma takiej usługi.")
    return path


def container_states():
    result = run(["docker", "ps", "-a", "--format", "{{.Names}}\t{{.State}}\t{{.Status}}"], timeout=20)
    if result.returncode != 0:
        raise ApiError(502, "Docker nie odpowiada.")
    rows = (line.split("\t") for line in result.stdout.splitlines())
    return {row[0]: (row[1], row[2]) for row in rows if len(row) == 3}


def list_stacks():
    """Zestawy dodane do panelu i te, które działają na serwerze, ale jeszcze w nim nie są."""
    result = run(["docker", "ps", "-a", "--format",
                  '{{.Names}}\t{{.Image}}\t{{.State}}\t{{.Status}}\t{{.Label "com.docker.compose.project"}}'], timeout=20)
    if result.returncode != 0:
        raise ApiError(502, "Docker nie odpowiada.")
    groups = {}
    for line in result.stdout.splitlines():
        name, image, state, status, project = (line.split("\t") + [""] * 5)[:5]
        kind = "project" if project else "container"
        groups.setdefault((kind, project or name), []).append(
            {"name": name, "image": image, "state": state, "status": status})
    directory = Path(settings()["STACKS_DIR"])
    adopted = []
    for path in sorted(directory.glob("*.conf")):
        meta = read_meta(path)
        containers = groups.pop((meta.get("KIND"), meta.get("NAME")), [])
        running = sum(item["state"] == "running" for item in containers)
        for item in containers:
            # Zakończona migracja w działającym zestawie to nie awaria.
            item["finished"] = running > 0 and item["state"] == "exited" and item["status"].startswith("Exited (0)")
        adopted.append({"name": meta["NAME"], "url": meta.get("URL", ""), "containers": containers, "running": running,
                        "total": sum(not item["finished"] for item in containers)})
    own = {"dks-panel-tunnel"} | ({"haproxy"} if settings()["HAPROXY_RUNTIME"] == "container" else set())
    found = [{"name": name, "containers": [item["name"] for item in containers],
              "running": sum(item["state"] == "running" for item in containers)}
             for (_, name), containers in sorted(groups.items(), key=lambda item: item[0][1])
             if NAME_RE.match(name) and name not in own and not (BASE_DIR / name / ".service.conf").is_file()]
    return {"adopted": adopted, "found": found}


def stack_logs(name):
    path = Path(settings()["STACKS_DIR"]) / f"{name}.conf"
    if not path.is_file():
        raise ApiError(404, "Nie ma takiego zestawu.")
    project = read_meta(path).get("KIND") == "project"
    args = ["docker", "compose", "-p", name, "logs", "--no-color", "--tail", "100"] if project \
        else ["docker", "logs", "--tail", "200", name]
    return {"text": run(args, timeout=30).stdout}


def change_stack(name, action, body):
    args = [SCRIPT, f"--{action}", name]
    if action == "adopt" and body.get("url"):
        args += ["--url", text_field(body, "url", "adres")]
    return script_result(run(args))


def list_services():
    states = container_states()
    services = []
    for path in sorted(BASE_DIR.glob("*/.service.conf")):
        meta = read_meta(path)
        name = meta.get("NAME", path.parent.name)
        state, status = states.get(name, ("missing", "Brak kontenera"))
        services.append({
            "name": name,
            "image": meta.get("IMAGE", ""),
            "mode": meta.get("MODE", ""),
            "fqdn": meta.get("FQDN", ""),
            "externalPort": meta.get("EXT_PORT", ""),
            "port": meta.get("PORT", ""),
            "url": service_url(meta),
            "cloudflare": meta.get("CLOUDFLARE") == "1",
            "cfAccount": meta.get("CF_ACCOUNT", ""),
            "memory": memory_megabytes(meta.get("MEMORY", "")),
            "cpus": meta.get("CPUS", ""),
            "pinned": meta.get("PINNED") == "1",
            "previousImage": meta.get("PREVIOUS_IMAGE", ""),
            "state": state,
            "status": status,
            "group": meta.get("GROUP", ""),
            "links": [line[5:] for line in path.read_text(encoding="utf-8").splitlines() if line.startswith("LINK=")],
            "network": meta.get("NETWORK", "") or (f"grp_{meta['GROUP']}" if meta.get("GROUP") else ""),
        })
    return services


def list_networks():
    ids = run(["docker", "network", "ls", "-q"], timeout=20)
    if ids.returncode != 0:
        raise ApiError(502, "Docker nie odpowiada.")
    result = run(["docker", "network", "inspect", *ids.stdout.split()], timeout=20)
    try:
        details = json.loads(result.stdout)
    except ValueError:
        raise ApiError(502, "Nie udało się odczytać sieci Dockera.") from None
    users = {}
    for service in list_services():
        shared = set() if service["mode"] == "internal" or settings()["PROXY"] == "nginx" else {PROXY_NETWORK}
        for network in ({service["network"]} | shared) - {""}:
            users.setdefault(network, []).append(service["name"])
    networks = []
    for item in details:
        # Sieci powiązań panel pokazuje jako powiązania, nie jako osobne sieci.
        if item["Name"] in ("bridge", "host", "none") or "docker-service.link" in (item.get("Labels") or {}):
            continue
        config = (item.get("IPAM") or {}).get("Config") or []
        networks.append({
            "name": item["Name"],
            "group": (item.get("Labels") or {}).get("docker-service.group", ""),
            "subnet": ", ".join(entry.get("Subnet", "") for entry in config),
            "services": users.get(item["Name"], []),
            "shared": item["Name"] == PROXY_NETWORK,
        })
    return sorted(networks, key=lambda network: (not network["group"], network["name"]))


def list_ports():
    result = run([SCRIPT, "--ports", "--porcelain"], timeout=60)
    if result.returncode != 0:
        raise ApiError(502, result.stdout.strip()[-2000:] or "Nie udało się odczytać portów.")
    rows = (line.split("\t") for line in result.stdout.splitlines())
    return [dict(zip(("port", "kind", "owner", "target"), row)) for row in rows if len(row) == 4]


def set_ports(name, body):
    args = []
    if body.get("mode") in ("port", "internal"):
        args += ["--mode", body["mode"]]
    for key, option in (("externalPort", "--external-port"), ("port", "--port")):
        value = body.get(key)
        if value is None:
            continue
        if not isinstance(value, int) or isinstance(value, bool) or not 1 <= value <= 65535:
            raise ApiError(400, "Port musi być liczbą od 1 do 65535.")
        args += [option, str(value)]
    if not args:
        raise ApiError(400, "Podaj port.")
    return script_result(run([SCRIPT, "--name", name, *args]))


def group_args(body):
    group, subnet = body.get("group"), body.get("subnet") or ""
    if not isinstance(group, str) or not NAME_RE.match(group):
        raise ApiError(400, "Nazwa grupy: 2-63 znaki, małe litery, cyfry, - i _.")
    if not isinstance(subnet, str) or (subnet and not SUBNET_RE.match(subnet)):
        raise ApiError(400, "Podsieć ma format 10.50.1.0/24.")
    return group, (["--subnet", subnet] if subnet else [])


def service_volumes(name):
    directory = service_dir(name)
    lines = (directory / ".service.conf").read_text(encoding="utf-8").splitlines()
    return {"volumes": [line[7:] for line in lines if line.startswith("VOLUME=")],
            "compose": (directory / "compose.yaml").read_text(encoding="utf-8")}


def set_volumes(name, body):
    """Panel wysyła pełną listę; skrypt dostaje tylko różnicę."""
    current, wanted = service_volumes(name)["volumes"], body.get("volumes")
    if not isinstance(wanted, list) or len(wanted) > 32:
        raise ApiError(400, "Nieprawidłowa lista wolumenów.")
    if body.get("previous") != current:
        raise ApiError(409, "Wolumeny zmieniły się w międzyczasie. Otwórz okno ponownie.")
    wanted = [text_field({"volume": volume}, "volume", "wolumen") for volume in wanted]
    args = []
    for volume in current:
        if volume not in wanted:
            args += ["--detach-volume", volume.split(":")[0]]
    for volume in wanted:
        if volume not in current:
            args += ["--add-volume", volume]
    if not args:
        raise ApiError(400, "Lista wolumenów się nie zmieniła.")
    return script_result(run([SCRIPT, "--name", name, *args]))


def update_service(name, body):
    args = [SCRIPT, "--update", name]
    if body.get("image"):
        args += ["--image", text_field(body, "image", "obraz")]
    if body.get("backup") is True:
        args.append("--backup-first")
    return script_result(run(args, timeout=BACKUP_TIMEOUT))


def list_backups():
    directory = Path(settings()["SERVICE_BACKUP_DIR"])
    groups = {}
    for path in directory.glob("*/*.tar.gz"):
        identifier = path.name[:-len(".tar.gz")]
        if BACKUP_RE.match(identifier) and NAME_RE.match(path.parent.name):
            groups.setdefault(path.parent.name, []).append({"id": identifier, "size": path.stat().st_size})
    names = {path.parent.name for path in BASE_DIR.glob("*/.service.conf")}
    return {"remote": bool(settings()["SERVICE_BACKUP_REMOTE"]), "services": [
        {"name": name, "exists": name in names,
         "items": sorted(groups.get(name, []), key=lambda item: item["id"], reverse=True)}
        for name in sorted(names | set(groups))]}


def restore_backup(body):
    name, identifier = body.get("service"), body.get("id")
    if not isinstance(name, str) or not NAME_RE.match(name) \
            or not isinstance(identifier, str) or not BACKUP_RE.match(identifier):
        raise ApiError(400, "Nieprawidłowa kopia.")
    if body.get("confirm") != name:
        raise ApiError(400, "Wpisz nazwę usługi, aby potwierdzić.")
    return script_result(run([SCRIPT, "--restore", name, "--from", identifier, "--yes"], timeout=BACKUP_TIMEOUT))


def cloudflare_accounts():
    config = settings()
    directory = Path(config["CLOUDFLARE_ACCOUNTS_DIR"])
    files = [("domyslne", Path(config["CLOUDFLARE_TOKEN_FILE"]))]
    files += [(path.name[:-len(".token")], path) for path in sorted(directory.glob("*.token"))]
    accounts = []
    for name, path in files:
        if path.is_file() and path.stat().st_size > 0:
            domains = directory / f"{name}.domains"
            text = domains.read_text(encoding="utf-8").strip() if domains.is_file() else ""
            accounts.append({"name": name, "globalKey": ":" in path.read_text(encoding="utf-8"), "domains": [item for item in text.split(", ") if item]})
    return accounts


def cloudflare_info():
    """Zwraca tylko informację, że tokeny są ustawione, nigdy ich treść."""
    config = settings()
    env_file = Path(config["HAPROXY_COMPOSE_DIR"]) / ".env"
    supported = config["HAPROXY_RUNTIME"] == "container" and (env_file.parent / "compose.yaml").is_file()
    env = read_meta(env_file) if supported and env_file.is_file() else {}
    enabled = "tunnel" in env.get("COMPOSE_PROFILES", "")
    return {
        "accounts": cloudflare_accounts(),
        "tunnelSupported": supported,
        "tunnelToken": bool(env.get("TUNNEL_TOKEN")),
        "tunnelEnabled": enabled,
        "tunnelRunning": enabled and container_states().get("cloudflared", ("",))[0] == "running",
    }


def change_cloudflare(action, body):
    if action == "tunnel":
        return script_result(run([SCRIPT, "--tunnel", "on" if body.get("enabled") is True else "off"]))
    option = {"token": "--cloudflare-token", "tunnel-token": "--tunnel-token"}.get(action)
    if not option:
        raise ApiError(404, "Nie znaleziono.")
    token = body.get("token")
    if not isinstance(token, str) or "\0" in token or len(token) > 4096:
        raise ApiError(400, "Nieprawidłowy token.")
    args = [SCRIPT, option]
    if action == "token":
        account = body.get("account")
        if not isinstance(account, str) or not CF_ACCOUNT_RE.match(account):
            raise ApiError(400, "Nazwa konta: małe litery, cyfry i -, np. fundacja.")
        args += ["--cf-account", account]
        if GLOBAL_KEY_RE.match(token.strip()):
            email = body.get("email")
            if body.get("acceptGlobalKey") is not True:
                raise ApiError(400, "To globalny klucz API. Potwierdź, że znasz ryzyko, albo użyj osobnego tokenu.")
            if not isinstance(email, str) or not EMAIL_RE.match(email):
                raise ApiError(400, "Podaj e-mail konta Cloudflare, do którego należy klucz.")
            args += ["--cf-email", email, "--yes"]
    return script_result(run(args, stdin=token))


def list_docker_users():
    result = run([SCRIPT, "--docker-users", "--porcelain"], timeout=30)
    if result.returncode != 0:
        raise ApiError(502, result.stdout.strip()[-500:] or "Nie udało się odczytać grupy docker.")
    rows = [line.split("\t") for line in result.stdout.splitlines()]
    return [{"name": row[0], "member": row[1] == "1"} for row in rows if len(row) == 2]


def change_docker_user(body):
    name = body.get("name")
    if not isinstance(name, str) or not ACCOUNT_RE.match(name):
        raise ApiError(400, "Nieprawidłowa nazwa konta.")
    if body.get("member") is True:
        if body.get("confirm") != name:
            raise ApiError(400, "Wpisz nazwę konta, aby potwierdzić.")
        return script_result(run([SCRIPT, "--docker-user-add", name, "--yes"]))
    return script_result(run([SCRIPT, "--docker-user-remove", name]))


def set_limits(name, body):
    memory, cpus = body.get("memory"), body.get("cpus")
    if not (memory is None or (isinstance(memory, int) and not isinstance(memory, bool) and 16 <= memory <= 9_999_999)):
        raise ApiError(400, "Limit pamięci: co najmniej 16 MB albo puste pole.")
    if not (cpus is None or (isinstance(cpus, (int, float)) and not isinstance(cpus, bool) and 0.01 <= cpus <= 999)):
        raise ApiError(400, "Limit procesora: liczba rdzeni, np. 0,5, albo puste pole.")
    return script_result(run([SCRIPT, "--name", name, "--memory", f"{memory}m" if memory else "0",
                              "--cpus", f"{cpus:.2f}" if cpus else "0"]))


def notifications():
    """Adres webhooka i hasło do poczty są sekretami, więc panel ich nie zwraca."""
    config = settings()
    try:
        saved = json.loads(Path(config["NOTIFY_FILE"]).read_text(encoding="utf-8"))
    except (FileNotFoundError, ValueError):
        saved = {}
    webhook, email = saved.get("webhook"), saved.get("email")
    problems = Path(config["STATE_DIR"]) / "problems"
    return {
        "webhook": {"type": webhook["type"], "host": urllib.parse.urlsplit(webhook["url"]).hostname} if webhook else None,
        "email": {key: value for key, value in email.items() if key != "password"} if email else None,
        "problems": [line.split("\t", 1)[1] for line in problems.read_text(encoding="utf-8").splitlines() if "\t" in line]
        if saved and problems.is_file() else [],
    }


def change_link(option, body):
    pair = [body.get("first"), body.get("second")]
    if not all(isinstance(name, str) and NAME_RE.match(name) for name in pair):
        raise ApiError(400, "Wybierz dwie usługi.")
    return script_result(run([SCRIPT, option, ":".join(pair)]))


def set_network(name, body):
    network = body.get("network")
    if network:
        if not isinstance(network, str) or not NETWORK_RE.match(network):
            raise ApiError(400, "Nieprawidłowa nazwa sieci.")
        args = ["--network", network]
    else:
        group, subnet = group_args(body)
        args = ["--group", group, *subnet]
    return script_result(run([SCRIPT, "--name", name, *args]))


def read_env(name):
    path = service_dir(name) / ".env"
    text = path.read_text(encoding="utf-8") if path.is_file() else ""
    return {"text": text, "version": hashlib.sha256(text.encode()).hexdigest()}


def script_result(result):
    message = result.stdout.strip()[-4000:]
    if result.returncode not in (0, EXIT_NOT_RUNNING, *PARTIAL_CODES):
        raise ApiError(422, message or "Operacja nie powiodła się.")
    return {"healthy": result.returncode != EXIT_NOT_RUNNING, "partial": result.returncode in PARTIAL_CODES,
            "output": message}


def text_field(body, key, label, required=True):
    value = body.get(key, "")
    if not isinstance(value, str) or "\0" in value or len(value) > 512:
        raise ApiError(400, f"Nieprawidłowa wartość: {label}.")
    value = value.strip()
    if required and not value:
        raise ApiError(400, f"Uzupełnij: {label}.")
    return value


def cf_account_args(body):
    account = body.get("cfAccount") or ""
    if account == "":
        return []
    if account != "auto" and (not isinstance(account, str) or not CF_ACCOUNT_RE.match(account)):
        raise ApiError(400, "Nieprawidłowe konto Cloudflare.")
    return ["--cf-account", account]


def create_service(name, body):
    """Składnię wartości sprawdza skrypt; tutaj tylko typy i to, czy usługa jest nowa."""
    if (BASE_DIR / name / ".service.conf").exists():
        raise ApiError(409, f"Usługa {name} już istnieje.")
    mode = body.get("mode")
    args = [SCRIPT, "--name", name, "--image", text_field(body, "image", "obraz")]
    if mode != "internal":
        args += ["--port", text_field(body, "port", "port w kontenerze")]
    if mode == "subdomain":
        args += ["--mode", mode, "--domain", text_field(body, "domain", "domena")]
        args += [f"--{flag}" for flag in ("tls", "cloudflare") if body.get(flag) is True]
        args += cf_account_args(body)
    elif mode == "port":
        args += ["--mode", mode, "--external-port", text_field(body, "externalPort", "port zewnętrzny")]
    elif mode == "internal":
        args += ["--mode", mode]
    else:
        raise ApiError(400, "Wybierz sposób udostępnienia usługi.")
    group = text_field(body, "group", "grupa", required=False)
    if group:
        args += ["--group", group]
    volumes = body.get("volumes", [])
    if not isinstance(volumes, list) or len(volumes) > 32:
        raise ApiError(400, "Nieprawidłowa lista wolumenów.")
    for volume in volumes:
        args += ["--volume", text_field({"volume": volume}, "volume", "wolumen")]
    if body.get("autoVolumes") is True:
        args.append("--auto-volumes")
    env = body.get("env", "")
    if not isinstance(env, str) or "\0" in env:
        raise ApiError(400, "Nieprawidłowa treść zmiennych.")

    with tempfile.NamedTemporaryFile("w", encoding="utf-8", prefix="docker-panel-") as env_file:
        if env.strip():
            env_file.write(env if env.endswith("\n") else env + "\n")
            env_file.flush()
            args += ["--env-file", env_file.name]
        return script_result(run(args, timeout=CREATE_TIMEOUT))


def remove_service(name, body):
    service_dir(name)
    if body.get("confirm") != name:
        raise ApiError(400, "Wpisz nazwę usługi, aby potwierdzić.")
    # Dane kasujemy tylko na wyraźne żądanie.
    keep = [] if body.get("deleteData") is True else ["--keep-data"]
    return script_result(run([SCRIPT, "--remove", name, "--yes", *keep]))


def registry_credentials():
    path = BASE_DIR / "registry" / ".credentials"
    if not path.is_file() or not (BASE_DIR / "registry" / ".service.conf").is_file():
        raise ApiError(404, "Rejestr nie jest uruchomiony.")
    return read_meta(path)


def registry_base():
    if REGISTRY_URL:
        return REGISTRY_URL
    result = run(["docker", "container", "inspect", "-f",
                  "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", "registry"], timeout=20)
    addresses = result.stdout.split() if result.returncode == 0 else []
    if not addresses:
        raise ApiError(502, "Kontener rejestru nie działa.")
    return f"http://{addresses[0]}:5000"


def registry_request(base, path, method="GET"):
    credentials = registry_credentials()
    basic = base64.b64encode(f"{credentials['USERNAME']}:{credentials['PASSWORD']}".encode()).decode()
    request = urllib.request.Request(f"{base}/v2/{path}", method=method, headers={
        "Authorization": f"Basic {basic}",
        "Accept": ", ".join((
            "application/vnd.oci.image.index.v1+json", "application/vnd.oci.image.manifest.v1+json",
            "application/vnd.docker.distribution.manifest.list.v2+json",
            "application/vnd.docker.distribution.manifest.v2+json", "application/json")),
    })
    # Bez proxy ze zmiennych środowiskowych: to adres lokalnego kontenera.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=10) as response:
            return response.read(), response.headers
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None, error.headers
        raise ApiError(502, f"Rejestr odpowiedział błędem {error.code}.") from None
    except (urllib.error.URLError, OSError):
        raise ApiError(502, "Rejestr nie odpowiada.") from None


def registry_info():
    if not (BASE_DIR / "registry" / ".service.conf").is_file():
        return {"configured": False}
    credentials = registry_credentials()
    info = {"configured": True, "username": credentials["USERNAME"], "repositories": [], "error": "",
            "domain": read_meta(BASE_DIR / "registry" / ".service.conf").get("FQDN", "")}
    try:
        base = registry_base()
        catalog, _ = registry_request(base, f"_catalog?n={MAX_REPOSITORIES}")
        for name in json.loads(catalog or b"{}").get("repositories") or []:
            tags, _ = registry_request(base, f"{urllib.parse.quote(name)}/tags/list")
            tags = json.loads(tags or b"{}").get("tags") or []
            # Repozytorium bez tagów zostaje w katalogu rejestru po usunięciu obrazów.
            if tags:
                info["repositories"].append({"name": name, "tags": sorted(tags)})
    except ApiError as error:
        info["error"] = error.message
    return info


def delete_image(body):
    repository, tag = body.get("repository"), body.get("tag")
    if not isinstance(repository, str) or not REPOSITORY_RE.match(repository) \
            or not isinstance(tag, str) or not TAG_RE.match(tag):
        raise ApiError(400, "Nieprawidłowa nazwa obrazu.")
    base = registry_base()
    _, headers = registry_request(base, f"{repository}/manifests/{tag}", "HEAD")
    digest = headers.get("Docker-Content-Digest", "")
    if not re.match(r"sha256:[0-9a-f]{64}\Z", digest):
        raise ApiError(404, "Nie ma takiego obrazu.")
    registry_request(base, f"{repository}/manifests/{digest}", "DELETE")
    return {}


def save_env(name, body):
    text = body.get("text")
    if not isinstance(text, str) or "\0" in text:
        raise ApiError(400, "Nieprawidłowa treść zmiennych.")
    if body.get("version") != read_env(name)["version"]:
        raise ApiError(409, "Plik .env zmienił się w międzyczasie. Otwórz zmienne ponownie.")
    if text and not text.endswith("\n"):
        text += "\n"
    return script_result(run([SCRIPT, "--apply-env", name], stdin=text))


class Handler(BaseHTTPRequestHandler):
    server_version = "docker-panel"
    sys_version = ""
    timeout = 30
    visitor = "-"

    def do_GET(self):
        self.dispatch(self.handle_get)

    def do_POST(self):
        self.dispatch(self.handle_post)

    def do_PUT(self):
        self.dispatch(self.handle_put)

    def require_allowed_origin(self):
        """Z zewnątrz tylko przez Cloudflare Access; lokalnie (tunel SSH) tylko po adresie lokalnym."""
        self.visitor = self.client_address[0]
        host = self.headers.get("Host", "").lower()
        name = host.rsplit(":", 1)[0] if ":" in host else host
        through_cloudflare = any(key.lower().startswith("cf-") for key in self.headers)
        if name in LOCAL_HOSTS and not through_cloudflare:
            return
        if not DOMAIN or name != DOMAIN or self.server.access is None:
            raise ApiError(403, "Ten adres nie prowadzi do panelu.")
        try:
            self.visitor = self.server.access.verify(self.headers.get("Cf-Access-Jwt-Assertion", ""))
        except AccessDenied as error:
            self.audit(f"access denied: {error}")
            raise ApiError(403, "Brak dostępu. Zaloguj się przez Cloudflare Access adresem z listy.") from None

    def dispatch(self, handler):
        try:
            self.require_allowed_origin()
            handler()
        except ApiError as error:
            self.send_json(error.status, {"error": error.message})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as error:  # pylint: disable=broad-except
            self.log_error("%s: %s", type(error).__name__, error)
            self.send_json(500, {"error": "Błąd panelu. Szczegóły: journalctl -u docker-panel"})

    def handle_get(self):
        if self.path in STATIC:
            filename, content_type = STATIC[self.path]
            self.send_body(200, (STATIC_DIR / filename).read_bytes(), content_type)
            return
        if self.path == "/api/setup":
            self.send_json(200, {"required": read_account() is None})
            return
        self.require_session()
        if self.path == "/api/account":
            account = read_account()
            totp = account.get("totp")
            self.send_json(200, {"username": account["username"], "twoFactor": bool(totp),
                                 "recoveryLeft": len(totp["recovery"]) if totp else 0})
            return
        if self.path == "/api/registry":
            self.send_json(200, registry_info())
            return
        if self.path == "/api/registry/credentials":
            self.audit("registry credentials")
            self.send_json(200, {"password": registry_credentials()["PASSWORD"]})
            return
        if self.path == "/api/networks":
            self.send_json(200, {"networks": list_networks()})
            return
        simple = {"/api/backups": list_backups, "/api/cloudflare": cloudflare_info,
                  "/api/stacks": list_stacks, "/api/usage": usage, "/api/notifications": notifications,
                  "/api/docker-users": lambda: {"users": list_docker_users()}}
        if self.path in simple:
            self.send_json(200, simple[self.path]())
            return
        match = STACK_ROUTE.match(self.path)
        if match and match.group(2) == "logs":
            self.send_json(200, stack_logs(match.group(1)))
            return
        if self.path == "/api/ports":
            self.send_json(200, {"ports": list_ports()})
            return
        if self.path == "/api/services":
            self.send_json(200, {"services": list_services()})
            return
        name, action = self.route()
        if action == "env":
            self.send_json(200, read_env(name))
        elif action == "volumes":
            self.send_json(200, service_volumes(name))
        elif action == "logs":
            service_dir(name)
            result = run(["docker", "logs", "--tail", "200", name], timeout=20)
            self.send_json(200, {"text": result.stdout})
        else:
            raise ApiError(405, "Niedozwolona metoda.")

    def handle_post(self):
        self.require_same_origin()
        if self.path in ("/api/login", "/api/setup"):
            body = self.read_json()
            if self.path == "/api/login":
                self.login(body)
            else:
                self.create_account(body)
            return
        session = self.require_session()
        if self.path == "/api/logout":
            with state_lock:
                sessions.pop(session, None)
                pending_totp.pop(session, None)
            self.send_json(200, {}, cookie=self.session_cookie("", 0))
            return
        if self.path.startswith("/api/account/2fa/"):
            self.two_factor(session, self.path.rsplit("/", 1)[1], self.read_json())
            return
        if self.path.startswith("/api/registry"):
            self.registry(self.path[len("/api/registry"):], self.read_json())
            return
        match = STACK_ROUTE.match(self.path)
        if match and match.group(2) != "logs":
            name, action = match.groups()
            body = self.read_json()
            self.audit(f"stack {action} {name}")
            self.send_json(200, change_stack(name, action, body))
            return
        if self.path == "/api/notifications":
            changes = {key: value for key, value in self.read_json().items() if key in ("webhook", "email")}
            self.audit("notifications")
            self.send_json(200, script_result(run([SCRIPT, "--notify-config"], stdin=json.dumps(changes))))
            return
        if self.path == "/api/notifications/test":
            self.send_json(200, script_result(run([SCRIPT, "--notify-test"], timeout=90)))
            return
        if self.path == "/api/backups/all":
            self.audit("backup all")
            self.send_json(200, script_result(run([SCRIPT, "--backup-all"], timeout=BACKUP_TIMEOUT)))
            return
        if self.path == "/api/backups/restore":
            body = self.read_json()
            self.audit(f"restore {body.get('service')!r} {body.get('id')!r}")
            self.send_json(200, restore_backup(body))
            return
        if self.path.startswith("/api/cloudflare/"):
            action = self.path.rsplit("/", 1)[1]
            body = self.read_json()
            self.audit(f"cloudflare {action!r}")
            self.send_json(200, change_cloudflare(action, body))
            return
        if self.path == "/api/docker-users":
            body = self.read_json()
            self.audit(f"docker-user {body.get('name')!r} member={body.get('member') is True}")
            self.send_json(200, change_docker_user(body))
            return
        if self.path == "/api/services":
            body = self.read_json()
            name = body.get("name")
            if not isinstance(name, str) or not NAME_RE.match(name):
                raise ApiError(400, "Nazwa usługi: 2-63 znaki, małe litery, cyfry, - i _.")
            self.audit(f"create {name}")
            self.send_json(200, create_service(name, body))
            return
        if self.path == "/api/networks":
            group, subnet = group_args(self.read_json())
            self.audit(f"network-create {group}")
            self.send_json(200, script_result(run([SCRIPT, "--network-create", group, *subnet])))
            return
        if self.path in ("/api/links", "/api/links/remove"):
            option = "--link" if self.path == "/api/links" else "--unlink"
            body = self.read_json()
            self.audit(f"{option} {body.get('first')!r} {body.get('second')!r}")
            self.send_json(200, change_link(option, body))
            return
        match = NETWORK_ROUTE.match(self.path)
        if match:
            self.audit(f"network-remove {match.group(1)}")
            self.send_json(200, script_result(run([SCRIPT, "--network-remove", match.group(1)])))
            return
        name, action = self.route()
        if action == "remove":
            body = self.read_json()
            self.audit(f"remove {name} delete_data={body.get('deleteData') is True}")
            self.send_json(200, remove_service(name, body))
            return
        if action in ("network", "ports", "volumes", "limits"):
            service_dir(name)
            body = self.read_json()
            self.audit(f"{action} {name}")
            self.send_json(200, {"network": set_network, "ports": set_ports, "volumes": set_volumes, "limits": set_limits}[action](name, body))
            return
        if action in ("backup", "update", "rollback", "cloudflare"):
            service_dir(name)
            body = self.read_json()
            self.audit(f"{action} {name}")
            if action == "update":
                result = update_service(name, body)
            elif action == "cloudflare":
                option = "--cloudflare" if body.get("enabled") is True else "--no-cloudflare"
                account = cf_account_args(body) if option == "--cloudflare" else []
                result = script_result(run([SCRIPT, "--name", name, option, *account]))
            else:
                result = script_result(run([SCRIPT, f"--{action}", name], timeout=BACKUP_TIMEOUT))
            self.send_json(200, result)
            return
        if action not in ("start", "stop", "restart"):
            raise ApiError(405, "Niedozwolona metoda.")
        service_dir(name)
        self.audit(f"{action} {name}")
        self.send_json(200, script_result(run([SCRIPT, f"--{action}", name])))

    def handle_put(self):
        self.require_same_origin()
        self.require_session()
        name, action = self.route()
        if action != "env":
            raise ApiError(405, "Niedozwolona metoda.")
        body = self.read_json()
        self.audit(f"env {name}")
        self.send_json(200, save_env(name, body))

    def route(self):
        match = ROUTE.match(self.path)
        if not match:
            raise ApiError(404, "Nie znaleziono.")
        return match.groups()

    def login(self, body):
        self.require_unlocked()
        account = read_account()
        if account is None:
            raise ApiError(409, "Najpierw załóż konto.")
        # Obie wartości sprawdzamy zawsze, żeby czas odpowiedzi nie zdradzał loginu.
        valid = same(body.get("username", ""), account["username"]) \
            & password_matches(account, body.get("password", ""))
        if valid and account.get("totp"):
            if not body.get("code"):
                self.send_json(200, {"codeRequired": True})
                return
            self.count_attempt(use_second_factor(body["code"]), "Nieprawidłowy kod.")
        else:
            self.count_attempt(valid, "Nieprawidłowy login lub hasło.")
        self.open_session(account)

    def create_account(self, body):
        self.require_unlocked()
        if read_account() is not None:
            raise ApiError(409, "Konto już istnieje. Zaloguj się.")
        try:
            token = TOKEN_FILE.read_text(encoding="utf-8").strip()
        except FileNotFoundError:
            raise ApiError(409, "Brak tokenu. Utwórz go na serwerze: sudo docker-panel --reset-account") from None
        valid = len(token) >= 32 and same(str(body.get("token", "")).strip(), token)
        self.count_attempt(valid, "Nieprawidłowy token.")

        username, password = body.get("username"), body.get("password")
        if not isinstance(username, str) or not USERNAME_RE.match(username):
            raise ApiError(400, "Login: 2-64 znaki, litery, cyfry oraz . _ @ -")
        if not isinstance(password, str) or not MIN_PASSWORD <= len(password) <= 256:
            raise ApiError(400, f"Hasło musi mieć co najmniej {MIN_PASSWORD} znaków.")
        salt = secrets.token_hex(16)
        account = {"username": username, "salt": salt, "iterations": HASH_ITERATIONS,
                   "hash": hash_password(password, salt, HASH_ITERATIONS)}
        try:
            write_private(ACCOUNT_FILE, json.dumps(account))
        except FileExistsError:
            raise ApiError(409, "Konto już istnieje. Zaloguj się.") from None
        TOKEN_FILE.unlink()
        self.audit("account created")
        self.open_session(account)

    def two_factor(self, session, action, body):
        self.require_unlocked()
        account = read_account()
        if action == "start":
            if account.get("totp"):
                raise ApiError(409, "Logowanie dwuskładnikowe jest już włączone.")
            self.count_attempt(password_matches(account, body.get("password", "")), "Nieprawidłowe hasło.", 403)
            secret = base64.b32encode(secrets.token_bytes(20)).decode()
            with state_lock:
                pending_totp[session] = secret
            label = urllib.parse.quote(f"Panel Docker:{account['username']}")
            self.send_json(200, {"secret": secret, "uri": f"otpauth://totp/{label}?secret={secret}&issuer=Panel%20Docker"})
        elif action == "enable":
            with state_lock:
                secret = pending_totp.get(session)
            if not secret:
                raise ApiError(409, "Zacznij włączanie od nowa.")
            counter = totp_counter(secret, re.sub(r"\s", "", str(body.get("code", ""))))
            self.count_attempt(counter is not None, "Nieprawidłowy kod. Sprawdź, czy telefon i serwer mają dobrą godzinę.", 403)
            codes = [secrets.token_hex(8) for _ in range(8)]
            with account_lock:
                account = read_account()
                account["totp"] = {"secret": secret, "last": counter, "recovery": [recovery_hash(code) for code in codes]}
                save_account(account)
            with state_lock:
                pending_totp.pop(session, None)
                # Sesje otwarte samym hasłem muszą zalogować się ponownie.
                for key in [key for key in sessions if key != session]:
                    del sessions[key]
            self.audit("2fa enabled")
            self.send_json(200, {"recovery": ["-".join(re.findall("....", code)) for code in codes]})
        elif action == "disable":
            valid = password_matches(account, body.get("password", "")) and use_second_factor(body.get("code", ""))
            self.count_attempt(valid, "Nieprawidłowe hasło lub kod.", 403)
            remove_totp()
            self.audit("2fa disabled")
            self.send_json(200, {})
        else:
            raise ApiError(404, "Nie znaleziono.")

    def registry(self, action, body):
        if action == "":
            domain = body.get("domain")
            if not isinstance(domain, str) or not DOMAIN_RE.match(domain.strip()):
                raise ApiError(400, "Podaj domenę rejestru, np. registry.example.com")
            self.audit("registry setup")
            self.send_json(200, script_result(run([SCRIPT, "--registry", domain.strip()], timeout=CREATE_TIMEOUT)))
        elif action == "/delete":
            self.audit(f"registry delete {body.get('repository')!r}:{body.get('tag')!r}")
            self.send_json(200, delete_image(body))
        elif action == "/gc":
            self.audit("registry gc")
            self.send_json(200, script_result(run([SCRIPT, "--registry-gc"], timeout=CREATE_TIMEOUT)))
        else:
            raise ApiError(404, "Nie znaleziono.")

    def require_unlocked(self):
        with state_lock:
            if time.monotonic() < login_state["locked_until"]:
                raise ApiError(429, "Zbyt wiele prób. Odczekaj minutę.")

    def count_attempt(self, valid, message, status=401):
        with state_lock:
            if valid:
                login_state["failures"] = 0
                return
            login_state["failures"] += 1
            if login_state["failures"] >= MAX_FAILURES:
                login_state.update(failures=0, locked_until=time.monotonic() + LOCKOUT_SECONDS)
        self.audit("authentication failed")
        raise ApiError(status, message)

    def open_session(self, account):
        session = secrets.token_urlsafe(32)
        now = time.monotonic()
        with state_lock:
            for key in [key for key, (expires, _) in sessions.items() if expires < now]:
                del sessions[key]
                pending_totp.pop(key, None)
            sessions[session] = (now + SESSION_TTL, account["hash"])
        self.audit("login")
        self.send_json(200, {}, cookie=self.session_cookie(session, SESSION_TTL))

    def require_session(self):
        try:
            cookie = SimpleCookie(self.headers.get("Cookie", ""))
        except CookieError:
            cookie = {}
        session = cookie["panel_session"].value if "panel_session" in cookie else ""
        account = read_account()
        with state_lock:
            expires, digest = sessions.get(session, (0, ""))
        # Reset konta na serwerze unieważnia też otwarte sesje.
        if expires < time.monotonic() or account is None or account["hash"] != digest:
            raise ApiError(401, "Zaloguj się.")
        return session

    def require_same_origin(self):
        # Własny nagłówek wymusza preflight CORS, którego panel nie obsługuje.
        if self.headers.get("X-Docker-Panel") != "1":
            raise ApiError(403, "Żądanie spoza panelu.")

    def session_cookie(self, value, max_age):
        cookie = f"panel_session={value}; Path=/; HttpOnly; SameSite=Strict; Max-Age={max_age}"
        if self.headers.get("X-Forwarded-Proto") == "https":
            cookie += "; Secure"
        return cookie

    def read_json(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise ApiError(400, "Nieprawidłowe żądanie.") from None
        if not 0 <= length <= MAX_BODY:
            self.close_connection = True
            raise ApiError(413, "Za duże żądanie.")
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            raise ApiError(400, "Nieprawidłowy JSON.") from None
        if not isinstance(body, dict):
            raise ApiError(400, "Nieprawidłowe żądanie.")
        return body

    def send_json(self, status, payload, cookie=None):
        self.send_body(status, json.dumps(payload).encode(), "application/json", cookie)

    def send_body(self, status, body, content_type, cookie=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; img-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(body)

    def audit(self, message):
        print(f"audit client={self.visitor} {message}", flush=True)

    def log_request(self, code="-", size="-"):
        pass


def init_token():
    if not ACCOUNT_FILE.exists() and not TOKEN_FILE.exists():
        create_token()


def reset_account():
    ACCOUNT_FILE.unlink(missing_ok=True)
    TOKEN_FILE.unlink(missing_ok=True)
    create_token()
    print(f"Konto usunięte. Nowy token do założenia konta jest w {TOKEN_FILE}")


def remove_totp():
    with account_lock:
        account = read_account()
        if account and account.pop("totp", None):
            save_account(account)


def reset_two_factor():
    if read_account() is None:
        sys.exit("Konto nie istnieje.")
    remove_totp()
    print("Logowanie dwuskładnikowe wyłączone. Zaloguj się samym hasłem i włącz je ponownie w widoku Konto.")


def main():
    commands = {"--init": init_token, "--reset-account": reset_account, "--reset-2fa": reset_two_factor}
    if len(sys.argv) > 1:
        if len(sys.argv) > 2 or sys.argv[1] not in commands:
            sys.exit("Użycie: docker-panel [--init | --reset-account | --reset-2fa]")
        commands[sys.argv[1]]()
        return
    init_token()
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    server.daemon_threads = True
    team, audience, emails = (os.environ.get(key, "") for key in ("ACCESS_TEAM", "ACCESS_AUD", "ACCESS_EMAILS"))
    server.access = Access(team, audience, emails.split(",")) if DOMAIN and team and audience and emails else None
    print(f"Panel: http://{HOST}:{PORT}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
