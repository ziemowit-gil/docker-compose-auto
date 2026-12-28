#!/usr/bin/env python3
"""Powiadomienia docker-service: webhook (ntfy, Slack, Discord, JSON) i e-mail. Biblioteka standardowa.

Użycie: notify.py save            ustawienia w JSON ze standardowego wejścia
        notify.py send problem|ok treść ze standardowego wejścia
Bez żadnego kanału "send" nic nie robi. Ustawienia są w pliku czytelnym tylko dla roota.
"""
import json
import os
import re
import smtplib
import socket
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request
from email.message import EmailMessage
from pathlib import Path

CONFIG = Path(os.environ.get("NOTIFY_FILE", "/etc/docker-service-notify.json"))
WEBHOOKS = ("ntfy", "slack", "discord", "json")
ADDRESS = re.compile(r"[^@\s,<>]+@[^@\s,<>]+\.[^@\s,<>]+\Z")
TIMEOUT = 20


class NotifyError(Exception):
    pass


def load():
    try:
        return json.loads(CONFIG.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}


def check_webhook(webhook):
    kind, url = webhook.get("type"), str(webhook.get("url", "")).strip()
    parts = urllib.parse.urlsplit(url)
    local = parts.hostname in ("127.0.0.1", "localhost")
    if kind not in WEBHOOKS:
        raise NotifyError("Nieznany rodzaj powiadomienia.")
    if not parts.hostname or not (parts.scheme == "https" or (parts.scheme == "http" and local)):
        raise NotifyError("Adres powiadomień musi zaczynać się od https://")
    return {"type": kind, "url": url}


def check_email(email, previous):
    result = {key: str(email.get(key, "")).strip() for key in ("host", "user", "from", "to")}
    result["security"] = email.get("security")
    if result["security"] not in ("starttls", "ssl"):
        raise NotifyError("Wybierz szyfrowanie STARTTLS albo SSL.")
    try:
        result["port"] = int(email.get("port"))
    except (TypeError, ValueError):
        raise NotifyError("Nieprawidłowy port serwera poczty.") from None
    if not re.fullmatch(r"[A-Za-z0-9.-]+", result["host"]) or not 1 <= result["port"] <= 65535:
        raise NotifyError("Nieprawidłowy adres serwera poczty.")
    recipients = [item.strip() for item in result["to"].split(",")]
    if not ADDRESS.match(result["from"]) or not all(ADDRESS.match(item) for item in recipients):
        raise NotifyError("Nieprawidłowy adres e-mail nadawcy lub odbiorcy.")
    result["to"] = ", ".join(recipients)
    # Puste hasło zostawia dotychczasowe, ale tylko dla tego samego serwera i loginu.
    same = previous and (previous["host"], previous["user"]) == (result["host"], result["user"])
    result["password"] = str(email.get("password") or (previous["password"] if same else ""))
    if result["user"] and not result["password"]:
        raise NotifyError("Podaj hasło do poczty.")
    return result


def save():
    changes, config = json.load(sys.stdin), load()
    if "webhook" in changes:
        config["webhook"] = check_webhook(changes["webhook"]) if changes["webhook"] else None
    if "email" in changes:
        config["email"] = check_email(changes["email"], config.get("email")) if changes["email"] else None
    config = {key: value for key, value in config.items() if value}
    if not config:
        CONFIG.unlink(missing_ok=True)
        return
    temporary = CONFIG.with_name(f".{CONFIG.name}.tmp")
    temporary.unlink(missing_ok=True)
    with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as file:
        json.dump(config, file)
    os.replace(temporary, CONFIG)


def send_webhook(webhook, status, title, message):
    text = f"{title}\n{message}"
    headers = {"Content-Type": "application/json"}
    if webhook["type"] == "ntfy":
        headers = {"Content-Type": "text/plain; charset=utf-8", "Priority": "high" if status == "problem" else "default",
                   "Tags": "warning" if status == "problem" else "white_check_mark"}
        body = text.encode()
    else:
        payload = {"slack": {"text": text}, "discord": {"content": text[:1900]},
                   "json": {"status": status, "host": socket.gethostname(), "title": title, "message": message}}
        body = json.dumps(payload[webhook["type"]]).encode()
    headers["User-Agent"] = "docker-service"
    try:
        with urllib.request.urlopen(urllib.request.Request(webhook["url"], body, headers), timeout=TIMEOUT):
            pass
    except urllib.error.HTTPError as error:
        raise NotifyError(f"Webhook odpowiedział błędem {error.code}.") from None
    except (urllib.error.URLError, OSError) as error:
        raise NotifyError(f"Webhook nie odpowiada: {getattr(error, 'reason', error)}") from None


def send_email(email, title, message):
    mail = EmailMessage()
    mail["Subject"], mail["From"], mail["To"] = title, email["from"], email["to"]
    mail.set_content(message)
    context = ssl.create_default_context()
    try:
        if email["security"] == "ssl":
            server = smtplib.SMTP_SSL(email["host"], email["port"], timeout=TIMEOUT, context=context)
        else:
            server = smtplib.SMTP(email["host"], email["port"], timeout=TIMEOUT)
        with server:
            if email["security"] == "starttls":
                server.starttls(context=context)
            if email["user"]:
                server.login(email["user"], email["password"])
            server.send_message(mail)
    except smtplib.SMTPAuthenticationError:
        raise NotifyError("Serwer poczty odrzucił login lub hasło.") from None
    except (smtplib.SMTPException, OSError) as error:
        raise NotifyError(f"Nie udało się wysłać e-maila: {error}") from None


def send(status, message):
    config = load()
    title = f"{'Problem' if status == 'problem' else 'OK'}: serwer {socket.gethostname()}"
    errors = []
    for channel, action in (("webhook", lambda item: send_webhook(item, status, title, message)),
                            ("email", lambda item: send_email(item, title, message))):
        if config.get(channel):
            try:
                action(config[channel])
            except NotifyError as error:
                errors.append(str(error))
    if errors:
        raise NotifyError(" ".join(errors))


def main():
    try:
        if sys.argv[1:] == ["save"]:
            save()
        elif len(sys.argv) == 3 and sys.argv[1] == "send" and sys.argv[2] in ("problem", "ok"):
            send(sys.argv[2], sys.stdin.read().strip())
        else:
            sys.exit("Użycie: notify.py save | send problem|ok")
    except NotifyError as error:
        sys.exit(str(error))
    except (ValueError, KeyError, TypeError, AttributeError):
        sys.exit("Nieprawidłowe ustawienia powiadomień.")


if __name__ == "__main__":
    main()
