# Wspólne środowisko testowe: wszystkie ścieżki w $ROOT, programy systemowe zastąpione atrapami.
TESTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export DS="$TESTS/../docker-service.sh"
export STUB_STATE="$ROOT/state" BASE_DIR="$ROOT/opt" BACKUP_DIR="$ROOT/backups" LOCK_FILE="$ROOT/lock"
export HAPROXY_CFG="$ROOT/haproxy/haproxy.cfg" HAPROXY_CONFD="$ROOT/haproxy/conf.d"
export HAPROXY_DEFAULTS_FILE="$ROOT/default-haproxy" HAPROXY_DROPIN="$ROOT/dropin/docker-service.conf"
export ALIAS_FILE_SYSTEM="$ROOT/profile.d/docker-aliases.sh" DOCKER_SERVICE_CONF="$ROOT/none"
export PATH="$TESTS/stubs:$PATH"
export HAPROXY_COMPOSE_DIR="$ROOT/haproxy-compose"
export CLOUDFLARE_TOKEN_FILE="$ROOT/cloudflare.token" CLOUDFLARE_HELPER="$TESTS/../cloudflare.py"
export CERTBOT_CLOUDFLARE_INI="$ROOT/cloudflare.ini"
export SERVICE_BACKUP_DIR="$ROOT/service-backups"
export NOTIFY_FILE="$ROOT/notify.json" NOTIFY_HELPER="$TESTS/../notify.py" STATE_DIR="$ROOT/check-state"
export DISK_ALERT_PERCENT=101  # wynik nie może zależeć od dysku, na którym idą testy
export NGINX_CONFD="$ROOT/nginx/conf.d"
unset SUDO_USER
export CERTBOT_DIR="$ROOT/letsencrypt" ACME_WEBROOT="$ROOT/acme"
mkdir -p "$BASE_DIR" "$ROOT/haproxy" "$STUB_STATE/home"
[[ -f "$HAPROXY_CFG" ]] || printf 'global\n    daemon\n\ndefaults\n    mode http\n' >"$HAPROXY_CFG"
