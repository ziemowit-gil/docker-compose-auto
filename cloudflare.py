#!/usr/bin/env python3
"""Rekordy DNS i trasy tunelu Cloudflare dla docker-service. Tylko biblioteka standardowa.

Użycie: cloudflare.py check|ensure|remove DOMENA
        cloudflare.py zones          domeny dostępne dla tokenu
        cloudflare.py tunnel-check   czy TUNNEL_TOKEN ma poprawną budowę
Token API i ustawienia przychodzą w zmiennych środowiskowych od docker-service.
Zmieniamy wyłącznie własne wpisy: rekordy z komentarzem "docker-service"
i trasy tunelu prowadzące do naszego HAProxy.
"""
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

API = os.environ.get("CLOUDFLARE_API", "https://api.cloudflare.com/client/v4")
TRACE_URL = os.environ.get("CLOUDFLARE_TRACE_URL", "https://1.1.1.1/cdn-cgi/trace")
TUNNEL_SERVICE = os.environ.get("CLOUDFLARE_TUNNEL_SERVICE", "http://haproxy:80")
COMMENT = "docker-service"
TIMEOUT = 20


class CloudflareError(Exception):
    pass


def auth_headers():
    # Dwukropek nie występuje w tokenach API, więc odróżnia zapis e-mail:klucz-globalny.
    email, separator, key = TOKEN.rpartition(":")
    return {"X-Auth-Email": email, "X-Auth-Key": key} if separator else {"Authorization": f"Bearer {TOKEN}"}


def api(method, path, body=None):
    request = urllib.request.Request(
        API + path, method=method, data=json.dumps(body).encode() if body is not None else None,
        headers={**auth_headers(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
            data = json.load(response)
    except urllib.error.HTTPError as error:
        try:
            messages = "; ".join(item.get("message", "") for item in json.load(error).get("errors", []))
        except ValueError:
            messages = ""
        raise CloudflareError(f"Cloudflare odrzucił żądanie ({error.code}): {messages or 'sprawdź uprawnienia tokenu'}") from None
    except (urllib.error.URLError, OSError, ValueError) as error:
        raise CloudflareError(f"Brak połączenia z API Cloudflare: {error}") from None
    if not data.get("success"):
        raise CloudflareError("Cloudflare zwrócił błąd: " + "; ".join(e.get("message", "") for e in data.get("errors", [])))
    return data.get("result")


def find_zone(domain):
    """Szuka strefy od najdłuższej nazwy: a.b.example.com, b.example.com, example.com."""
    labels = domain.split(".")
    for start in range(len(labels) - 1):
        name = ".".join(labels[start:])
        for zone in api("GET", "/zones?" + urllib.parse.urlencode({"name": name})) or []:
            if zone["name"] == name:
                return zone
    return None


def require_zone(domain):
    zone = find_zone(domain)
    if not zone:
        raise CloudflareError(f"Token nie ma dostępu do strefy domeny {domain}.")
    return zone


def address_records(zone, domain):
    query = urllib.parse.urlencode({"name": domain, "per_page": 100})
    return [record for record in api("GET", f"/zones/{zone}/dns_records?{query}") or []
            if record["name"].lower() == domain and record["type"] in ("A", "AAAA", "CNAME")]


def tunnel():
    """Token tunelu zawiera identyfikator konta (a) i tunelu (t)."""
    raw = os.environ.get("TUNNEL_TOKEN", "")
    if not raw:
        return None
    try:
        data = json.loads(base64.b64decode(raw + "=" * (-len(raw) % 4)))
        account, identifier = data["a"], data["t"]
    except (ValueError, KeyError, TypeError):
        raise CloudflareError("Nieprawidłowy TUNNEL_TOKEN w pliku .env HAProxy.") from None
    if not all(re.fullmatch(r"[0-9a-fA-F-]{32,36}", str(value)) for value in (account, identifier)):
        raise CloudflareError("Nieprawidłowy TUNNEL_TOKEN w pliku .env HAProxy.")
    return account, identifier


def public_ip():
    configured = os.environ.get("CLOUDFLARE_ORIGIN_IP", "")
    if configured:
        return configured
    try:
        with urllib.request.urlopen(TRACE_URL, timeout=TIMEOUT) as response:
            match = re.search(r"^ip=([0-9.]+)$", response.read().decode(), re.MULTILINE)
    except (urllib.error.URLError, OSError):
        match = None
    if not match:
        raise CloudflareError("Nie udało się ustalić publicznego adresu IPv4. Ustaw CLOUDFLARE_ORIGIN_IP.")
    return match.group(1)


def update_route(domain, present):
    account, identifier = tunnel()
    path = f"/accounts/{account}/cfd_tunnel/{identifier}/configurations"
    config = (api("GET", path) or {}).get("config") or {}
    ingress = config.get("ingress") or [{"service": "http_status:404"}]
    current = [rule for rule in ingress if rule.get("hostname", "").lower() == domain]
    if any(rule.get("service") != TUNNEL_SERVICE for rule in current):
        if present:
            raise CloudflareError(f"Tunel ma już inną trasę dla {domain}. Usuń ją w panelu Cloudflare.")
        return
    if bool(current) == present:
        return
    if present:
        # Ostatnia reguła musi łapać resztę ruchu, więc nowa trafia przed nią.
        ingress = [*ingress[:-1], {"hostname": domain, "service": TUNNEL_SERVICE}, ingress[-1]]
    else:
        ingress = [rule for rule in ingress if rule not in current]
    api("PUT", path, {"config": {**config, "ingress": ingress}})


def ensure(domain):
    details = require_zone(domain)
    zone, connection = details["id"], tunnel()
    if connection and details.get("account", {}).get("id", connection[0]) != connection[0]:
        raise CloudflareError(f"Tunel należy do innego konta Cloudflare niż domena {domain}. Użyj domeny z konta tunelu.")
    if connection:
        wanted = {"type": "CNAME", "content": f"{connection[1]}.cfargotunnel.com"}
    else:
        wanted = {"type": "A", "content": public_ip()}
    body = {**wanted, "name": domain, "proxied": True, "ttl": 1, "comment": COMMENT}

    records = address_records(zone, domain)
    foreign = [record for record in records if record.get("comment") != COMMENT]
    if foreign:
        same = all((record["type"], record["content"]) == (wanted["type"], wanted["content"]) for record in foreign)
        if not same:
            raise CloudflareError(f"Domena {domain} ma już rekord DNS spoza docker-service. Usuń go albo zmień ręcznie.")
        if connection:
            update_route(domain, True)
        return f"Rekord DNS {domain} już istnieje."
    # Najpierw trasa, potem DNS: rekord nie wskazuje wtedy na tunel bez trasy.
    if connection:
        update_route(domain, True)
    for record in records[1:]:
        api("DELETE", f"/zones/{zone}/dns_records/{record['id']}")
    if not records:
        api("POST", f"/zones/{zone}/dns_records", body)
    elif records[0]["type"] != wanted["type"]:
        # Zmiana A <-> CNAME w jednej transakcji, żeby domena ani na chwilę nie zniknęła.
        api("POST", f"/zones/{zone}/dns_records/batch", {"deletes": [{"id": records[0]["id"]}], "posts": [body]})
    elif any(records[0].get(key) != value for key, value in body.items() if key != "ttl"):
        api("PUT", f"/zones/{zone}/dns_records/{records[0]['id']}", body)
    return f"Rekord DNS {domain}: {wanted['type']} {wanted['content']}"


def remove(domain):
    details = require_zone(domain)
    zone, connection = details["id"], tunnel()
    for record in address_records(zone, domain):
        if record.get("comment") == COMMENT:
            api("DELETE", f"/zones/{zone}/dns_records/{record['id']}")
    if connection and details.get("account", {}).get("id", connection[0]) == connection[0]:
        update_route(domain, False)
    return f"Usunięto wpisy Cloudflare dla {domain}."


def zones():
    names = [zone["name"] for zone in api("GET", "/zones?per_page=50") or []]
    if not names:
        raise CloudflareError("Token działa, ale nie ma dostępu do żadnej domeny.")
    return "Domeny: " + ", ".join(sorted(names))


def tunnel_check():
    if not tunnel():
        raise CloudflareError("Brak tokenu tunelu.")
    return ""


def main():
    simple = {"zones": zones, "tunnel-check": tunnel_check}
    if len(sys.argv) == 2 and sys.argv[1] in simple:
        try:
            message = simple[sys.argv[1]]()
        except CloudflareError as error:
            sys.exit(str(error))
        if message:
            print(message)
        return
    commands = {"check": lambda domain: "" if find_zone(domain) else sys.exit(2), "ensure": ensure, "remove": remove}
    if len(sys.argv) != 3 or sys.argv[1] not in commands:
        sys.exit("Użycie: cloudflare.py check|ensure|remove DOMENA")
    if not TOKEN:
        sys.exit("Brak tokenu API Cloudflare.")
    try:
        message = commands[sys.argv[1]](sys.argv[2].lower())
    except CloudflareError as error:
        sys.exit(str(error))
    if message:
        print(message)


TOKEN = os.environ.get("CLOUDFLARE_API_TOKEN", "")

if __name__ == "__main__":
    main()
