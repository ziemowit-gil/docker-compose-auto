#!/usr/bin/env bash
# Instaluje docker-service i panel. Ponowne uruchomienie aktualizuje pliki i zachowuje konto panelu.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB=/usr/local/lib/docker-panel
CONF=/etc/docker-panel

die() { printf '[BŁĄD] %s\n' "$*" >&2; exit 1; }

install_script() {
  install -m 755 "$SRC/docker-service.sh" /usr/local/sbin/docker-service
  install -D -m 644 "$SRC/cloudflare.py" /usr/local/lib/docker-service/cloudflare.py
  install -m 644 "$SRC/notify.py" /usr/local/lib/docker-service/notify.py
  # Tylko instalacja: kopie włącza administrator, a sprawdzanie zapis ustawień powiadomień.
  install -m 644 "$SRC"/systemd/docker-service-backup.* "$SRC"/systemd/docker-service-check.* /etc/systemd/system/
  systemctl daemon-reload
  # Krótka nazwa; cudzego polecenia dks nie nadpisujemy.
  if [[ -L /usr/local/sbin/dks || -z "$(type -P dks)" ]]; then ln -sfn docker-service /usr/local/sbin/dks; fi
  install -m 755 "$SRC/setup-firewall.sh" /usr/local/sbin/docker-service-firewall
  [[ -e /etc/docker-service.conf ]] || install -m 644 "$SRC/docker-service.conf.example" /etc/docker-service.conf
}

install_panel() {
  command -v python3 >/dev/null || die "Panel wymaga python3."
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' || die "Panel wymaga Pythona 3.8 lub nowszego."
  install -d -m 755 "$LIB" "$LIB/static"
  install -m 644 "$SRC/panel/server.py" "$LIB/server.py"
  install -m 644 "$SRC"/panel/static/* "$LIB/static/"
  install -d -m 700 "$CONF"
  printf '#!/bin/sh\nexec python3 %s/server.py "$@"\n' "$LIB" >/usr/local/sbin/docker-panel
  chmod 755 /usr/local/sbin/docker-panel
  docker-panel --init
  install -m 644 "$SRC/systemd/docker-panel.service" /etc/systemd/system/docker-panel.service
  systemctl daemon-reload
  systemctl enable docker-panel
  systemctl restart docker-panel
}

# Nie nadpisuje istniejących plików, więc własne zmiany (np. ports) zostają.
install_if_missing() {
  if [[ -e "$2" ]]; then
    echo "Zostawiam istniejący plik: $2"
  else
    install -D -m 644 "$1" "$2"
  fi
}

install_haproxy_container() {
  docker compose version >/dev/null 2>&1 || die "Brak Docker Compose v2."
  if systemctl is-active --quiet haproxy; then
    die "HAProxy działa już jako usługa na hoście i zajmuje porty. Zatrzymaj ją (systemctl disable --now haproxy) albo użyj trybu host."
  fi
  if [[ -e /etc/haproxy/haproxy.cfg ]] && ! cmp -s "$SRC/haproxy/haproxy.cfg" /etc/haproxy/haproxy.cfg \
    && [[ ! -e /opt/haproxy/compose.yaml ]]; then
    die "/etc/haproxy/haproxy.cfg już istnieje. Przenieś go w inne miejsce, żeby użyć konfiguracji kontenerowej."
  fi
  if [[ -e /etc/docker-service.conf ]] && ! grep -Eq '^HAPROXY_RUNTIME=container' /etc/docker-service.conf; then
    if ! cmp -s "$SRC/docker-service.conf.example" /etc/docker-service.conf; then
      die "/etc/docker-service.conf ma własne ustawienia. Dopisz do niego wartości z haproxy/docker-service.conf i uruchom ponownie."
    fi
    rm /etc/docker-service.conf
  fi

  install_if_missing "$SRC/haproxy/docker-service.conf" /etc/docker-service.conf
  install_if_missing "$SRC/haproxy/haproxy.cfg" /etc/haproxy/haproxy.cfg
  install_if_missing "$SRC/haproxy/compose.yaml" /opt/haproxy/compose.yaml
  install -d -m 755 /etc/haproxy/conf.d
  # Obraz działa jako użytkownik haproxy (GID 99), który musi odczytać certyfikaty.
  install -d -m 750 -g 99 /etc/haproxy/certs

  install -d -m 755 /var/lib/docker-service/acme
  if [[ ! -e /opt/haproxy/.env ]]; then
    (umask 077; printf '%s\n' '# Tunel Cloudflare: usuń # z obu linii i wklej token.' \
      '#COMPOSE_PROFILES=tunnel' '#TUNNEL_TOKEN=' >/opt/haproxy/.env)
  fi

  docker network inspect haproxy_net >/dev/null 2>&1 || docker network create haproxy_net >/dev/null
  (cd /opt/haproxy && docker compose up -d)

  install -m 644 "$SRC"/systemd/docker-service-renew.* /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable --now docker-service-renew.timer
}

PANEL=1 HAPROXY=0
for arg in "$@"; do
  case "$arg" in
    --no-panel) PANEL=0 ;;
    --haproxy-container) HAPROXY=1 ;;
    *) die "Nieznana opcja: $arg (dostępne: --no-panel, --haproxy-container)" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Uruchom przez sudo."
if [[ $HAPROXY -eq 1 ]]; then install_haproxy_container; fi
install_script
if [[ $PANEL -eq 1 ]]; then
  install_panel
  echo "Panel: http://127.0.0.1:9180 (na serwerze). Token do założenia konta: sudo cat $CONF/token"
fi
echo "Skrypt: sudo dks --help (pełna nazwa: docker-service)"
