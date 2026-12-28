#!/usr/bin/env bash
# Panel na danych pokazowych, bez Dockera: bash tests/demo.sh
# Konto i usługi zostają w tests/.demo. Od zera: bash tests/demo.sh --fresh. Port: PANEL_PORT, domyślnie 9180.
set -euo pipefail
ROOT="${DEMO_DIR:-$(cd "$(dirname "$0")" && pwd)/.demo}"; export ROOT
if [[ "${1:-}" == "--fresh" ]]; then rm -rf "$ROOT"; fi
FIRST_RUN=0
if [[ ! -f "$ROOT/ready" ]]; then
  rm -rf "$ROOT"
  mkdir -p "$ROOT"
  FIRST_RUN=1
fi
trap 'exit 0' INT TERM
source "$(dirname "$0")/env.sh"
export HAPROXY_RUNTIME=container DOCKER_SERVICE_BIN="$DS" PANEL_CONF_DIR="$ROOT/panel"
export HAPROXY_CERT_DIR="$ROOT/haproxy/certs" HAPROXY_TLS_CERT=/usr/local/etc/haproxy/certs/ CERTBOT_EMAIL=test@example.com
mkdir -p "$HAPROXY_CERT_DIR"
if [[ $FIRST_RUN -eq 1 ]]; then
  cp "$TESTS/../haproxy/haproxy.cfg" "$HAPROXY_CFG"
  mkdir -p "$STUB_STATE/containers" "$HAPROXY_COMPOSE_DIR"
  cp "$TESTS/../haproxy/compose.yaml" "$HAPROXY_COMPOSE_DIR/"
  echo running >"$STUB_STATE/containers/haproxy"

  echo "Przygotowuję dane pokazowe…"
  {
    bash "$DS" -n sklep -i nginx:alpine -m subdomain -d sklep.example.com -p 80 --cloudflare
    bash "$DS" -n sklep-db -i postgres:16 -m internal --group sklep --memory 512m --cpus 1.5 --env POSTGRES_DB=sklep --env POSTGRES_PASSWORD=pokazowe
    bash "$DS" -n blog -i ghost:5 -m subdomain -d blog.example.com -p 2368 --env url=https://blog.example.com
    bash "$DS" --link blog:sklep
    bash "$DS" --stop blog
    bash "$DS" -n raporty -i postgres:16 -m port -e 5432 -p 5432 --auto-volumes
    bash "$DS" --backup sklep-db
    bash "$DS" --docker-user-add ania --yes
    bash "$DS" --registry registry.example.com
    bash "$DS" --network-create biuro --subnet 10.50.1.0/24
  } >"$ROOT/log" 2>&1 || { cat "$ROOT/log"; exit 1; }

  echo sha-2 >"$STUB_STATE/image-id"  # „nowsza wersja” do wypróbowania aktualizacji
  touch "$ROOT/ready"
fi

REGISTRY_PORT="${REGISTRY_PORT:-9185}"
export PANEL_REGISTRY_URL="http://127.0.0.1:$REGISTRY_PORT"
trap 'kill $(jobs -p) 2>/dev/null' EXIT
python3 "$TESTS/fake_registry.py" "$REGISTRY_PORT" &
python3 "$TESTS/../panel/server.py" --init
if [[ -f "$PANEL_CONF_DIR/token" ]]; then echo "Token do założenia konta: $(cat "$PANEL_CONF_DIR/token")"; fi
python3 "$TESTS/../panel/server.py" &
wait $!
