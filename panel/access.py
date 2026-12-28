"""Weryfikacja tokenu Cloudflare Access (JWT, RS256). Tylko biblioteka standardowa.

Panel sprawdza podpis sam, zamiast ufać, że Cloudflare jest dobrze ustawiony:
bez ważnego tokenu dla właściwej aplikacji i adresu z listy nikt nie zobaczy nawet logowania.
"""
import base64
import hashlib
import hmac
import json
import os
import threading
import time
import urllib.request

KEYS_TTL = 3600
RETRY_AFTER = 60
CLOCK_SKEW = 60
# Nagłówek DigestInfo dla SHA-256 z PKCS#1 v1.5 (RFC 8017)
SHA256_PREFIX = bytes.fromhex("3031300d060960864801650304020105000420")


class AccessDenied(Exception):
    pass


def decode(part):
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


def valid_signature(message, signature, modulus, exponent):
    size = (modulus.bit_length() + 7) // 8
    if modulus.bit_length() < 2048 or len(signature) != size:
        return False
    number = int.from_bytes(signature, "big")
    if number >= modulus:
        return False
    # Porównujemy cały blok, a nie wycinek, żeby nie dało się podrobić dopełnienia.
    tail = SHA256_PREFIX + hashlib.sha256(message).digest()
    expected = b"\x00\x01" + b"\xff" * (size - len(tail) - 3) + b"\x00" + tail
    return hmac.compare_digest(pow(number, exponent, modulus).to_bytes(size, "big"), expected)


class Access:
    def __init__(self, team, audience, emails):
        self.issuer = f"https://{team}.cloudflareaccess.com"
        # Podmiana adresu tylko w testach.
        self.certs_url = os.environ.get("ACCESS_CERTS_URL") or f"{self.issuer}/cdn-cgi/access/certs"
        self.audience = audience
        self.emails = {email.strip().lower() for email in emails if email.strip()}
        self.keys = {}
        self.loaded = float("-inf")
        self.lock = threading.Lock()

    def key(self, identifier):
        with self.lock:
            age = time.monotonic() - self.loaded
            # Nieznany klucz może oznaczać rotację, ale nie pozwalamy wymuszać pobierania bez końca.
            if age > KEYS_TTL or (identifier not in self.keys and age > RETRY_AFTER):
                self.loaded = time.monotonic()
                try:
                    with urllib.request.urlopen(self.certs_url, timeout=10) as response:
                        items = json.load(response)["keys"]
                    self.keys = {item["kid"]: (int.from_bytes(decode(item["n"]), "big"), int.from_bytes(decode(item["e"]), "big"))
                                 for item in items if item.get("kty") == "RSA"}
                except (OSError, ValueError, KeyError, TypeError):
                    if not self.keys:
                        raise AccessDenied("Nie udało się pobrać kluczy Cloudflare Access.") from None
            if identifier not in self.keys:
                raise AccessDenied("Nieznany klucz podpisu.")
            return self.keys[identifier]

    def verify(self, token):
        """Zwraca e-mail zalogowanej osoby albo zgłasza AccessDenied."""
        try:
            head, body, signature = token.split(".")
            header, claims = json.loads(decode(head)), json.loads(decode(body))
            if header["alg"] != "RS256":
                raise AccessDenied("Niedozwolony algorytm podpisu.")
            modulus, exponent = self.key(header["kid"])
            if not valid_signature(f"{head}.{body}".encode(), decode(signature), modulus, exponent):
                raise AccessDenied("Nieprawidłowy podpis.")
            now = time.time()
            audience = claims["aud"] if isinstance(claims["aud"], list) else [claims["aud"]]
            if claims["iss"] != self.issuer or self.audience not in audience:
                raise AccessDenied("Token innej aplikacji.")
            if claims["exp"] < now or claims.get("nbf", 0) > now + CLOCK_SKEW:
                raise AccessDenied("Token wygasł.")
            email = str(claims.get("email", "")).lower()
        except (ValueError, KeyError, TypeError, AttributeError):
            raise AccessDenied("Nieprawidłowy token.") from None
        if not email or email not in self.emails:
            raise AccessDenied("Tego adresu nie ma na liście.")
        return email
