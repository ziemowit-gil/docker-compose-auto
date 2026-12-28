#!/usr/bin/env bash
#
# docker-service: stawia usługi Docker Compose za HAProxy i dodaje aliasy CLI.
# Pomoc: docker-service --help. Wdrożenie i przykłady: README.md
#
set -Eeuo pipefail
umask 022
: "${HOME:=/root}"  # systemd nie ustawia HOME, a Docker trzyma tam logowanie do rejestru
export HOME
export LC_ALL=C  # zakresy [a-z] w walidacji nie mogą zależeć od locale

# ============================================================================
# KONFIGURACJA: DOPASUJ DO ŚRODOWISKA
# Zamiast edytować skrypt, wpisz własne wartości do /etc/docker-service.conf
# (wzór: docker-service.conf.example).
# ============================================================================
CONFIG_FILE="${DOCKER_SERVICE_CONF:-/etc/docker-service.conf}"
if [[ -r "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

: "${BASE_DIR:=/opt}"
: "${DOCKER_NETWORK:=haproxy_net}"
: "${BACKUP_DIR:=/var/backups/docker-service}"
: "${BACKUP_KEEP:=20}"
: "${LOCK_FILE:=/run/lock/docker-service.lock}"

# haproxy = dks sam prowadzi HAProxy; nginx = dks dopisuje strony do istniejącego nginx
: "${PROXY:=haproxy}"
: "${NGINX_CONFD:=/etc/nginx/conf.d}"
: "${NGINX_BIN:=nginx}"
: "${NGINX_UNIT:=nginx}"
# Wartości dyrektyw listen, rozdzielone średnikami. Bez słowa ssl w HTTPS certyfikat
# obsługuje HAProxy stojące przed nginx (np. BigBlueButton).
: "${NGINX_HTTP_LISTEN:=80;[::]:80}"
: "${NGINX_HTTPS_LISTEN:=443 ssl;[::]:443 ssl}"
: "${NGINX_MAX_BODY:=1g}"
if [[ "$PROXY" == "nginx" ]]; then
  HAPROXY_RUNTIME=host HAPROXY_FRONTEND="" HAPROXY_TLS_CERT=""
  : "${HAPROXY_CERT_DIR:=/etc/docker-service-certs}"
  : "${HAPROXY_CERT_GID:=0}"
  : "${CLOUDFLARE_IPS_FILE:=/etc/docker-service-cloudflare-ips.lst}"
fi

# host      = HAProxy jako usługa systemd na hoście
# container = HAProxy w kontenerze podpiętym do $DOCKER_NETWORK
: "${HAPROXY_RUNTIME:=host}"
: "${HAPROXY_CFG:=/etc/haproxy/haproxy.cfg}"
: "${HAPROXY_CONFD:=/etc/haproxy/conf.d}"
: "${HAPROXY_BIN:=haproxy}"
: "${HAPROXY_UNIT:=haproxy}"
: "${HAPROXY_DEFAULTS_FILE:=/etc/default/haproxy}"
: "${HAPROXY_DROPIN:=/etc/systemd/system/${HAPROXY_UNIT}.service.d/docker-service.conf}"
# Tylko dla HAPROXY_RUNTIME=container: nazwa kontenera i ścieżki wewnątrz niego.
: "${HAPROXY_CONTAINER:=haproxy}"
: "${HAPROXY_COMPOSE_DIR:=/opt/haproxy}"
: "${HAPROXY_CONTAINER_CFG:=/usr/local/etc/haproxy/haproxy.cfg}"
: "${HAPROXY_CONTAINER_CONFD:=/usr/local/etc/haproxy/conf.d}"

# Puste  = skrypt tworzy własny frontend HTTP (docker_http).
# Nazwa  = reguły trafiają do istniejącego frontendu z $HAPROXY_CFG.
: "${HAPROXY_FRONTEND:=}"
: "${BIND_ADDR:=*}"
: "${HTTP_PORT:=80}"
: "${HTTPS_PORT:=443}"
# TLS/SSL: plik PEM (certyfikat + klucz) lub katalog z plikami PEM. Puste = samo HTTP.
# Dotyczy tylko własnego frontendu; istniejący frontend ma własną konfigurację TLS.
: "${HAPROXY_TLS_CERT:=}"
# Katalog na hoście z plikami <domena>.pem, widoczny dla HAProxy jako $HAPROXY_TLS_CERT.
# Gdy ustawiony, na HTTPS przekierowywane są tylko domeny, które mają certyfikat.
: "${HAPROXY_CERT_DIR:=}"
: "${HAPROXY_CERT_GID:=99}"

# Certbot (opcja --tls), tylko z HAPROXY_RUNTIME=container. Wpisanie adresu oznacza
# zgodę na regulamin Let's Encrypt: https://letsencrypt.org/repository/
: "${CERTBOT_EMAIL:=}"
: "${CERTBOT_IMAGE:=certbot/certbot:latest}"
: "${CERTBOT_DIR:=/var/lib/docker-service/letsencrypt}"
: "${ACME_WEBROOT:=/var/lib/docker-service/acme}"
: "${ACME_CONTAINER:=haproxy-acme}"

# Adresy, którym wierzymy w sprawie IP klienta (opcja --cloudflare).
: "${CLOUDFLARE_IPS_FILE:=$(dirname "$HAPROXY_CFG")/cloudflare-ips.lst}"
if [[ "$HAPROXY_RUNTIME" == "container" ]]; then
  : "${CLOUDFLARE_IPS_HAPROXY:=$(dirname "$HAPROXY_CONTAINER_CFG")/cloudflare-ips.lst}"
else
  : "${CLOUDFLARE_IPS_HAPROXY:=$CLOUDFLARE_IPS_FILE}"
fi
# Stały adres kontenera cloudflared z haproxy/compose.yaml.
: "${CLOUDFLARED_IP:=10.209.0.10}"

# Istniejące zestawy pokazywane w panelu (--adopt): tylko wpisy, bez zmian w samych zestawach.
: "${STACKS_DIR:=/etc/docker-service-stacks.d}"

# Opcjonalny token API Cloudflare (plik roota, tryb 600). Gdy istnieje, usługi z --cloudflare
# dostają rekord DNS lub trasę tunelu, a certbot potwierdza domeny przez DNS.
: "${CLOUDFLARE_TOKEN_FILE:=/etc/docker-service-cloudflare.token}"
# Kolejne konta Cloudflare: <nazwa>.token i <nazwa>.domains (lista domen dla panelu).
: "${CLOUDFLARE_ACCOUNTS_DIR:=/etc/docker-service-cloudflare.d}"
: "${CLOUDFLARE_ORIGIN_IP:=}"
: "${CLOUDFLARE_HELPER:=/usr/local/lib/docker-service/cloudflare.py}"
: "${CERTBOT_CLOUDFLARE_IMAGE:=certbot/dns-cloudflare:latest}"
: "${CERTBOT_CLOUDFLARE_INI:=/var/lib/docker-service/cloudflare.ini}"
: "${CERTBOT_CLOUDFLARE_DIR:=/var/lib/docker-service/cloudflare}"

# Kopie danych usług. Zawierają też zmienne z hasłami, więc katalog czyta tylko root.
: "${SERVICE_BACKUP_DIR:=/var/backups/docker-service-data}"
: "${SERVICE_BACKUP_KEEP:=7}"
# Opcjonalnie drugi serwer, np. kopie@backup.example.com:/kopie (rsync przez SSH, klucz roota).
: "${SERVICE_BACKUP_REMOTE:=}"

# Powiadomienia o awariach (--check uruchamia timer co 2 minuty).
: "${NOTIFY_FILE:=/etc/docker-service-notify.json}"
: "${NOTIFY_HELPER:=/usr/local/lib/docker-service/notify.py}"
: "${STATE_DIR:=/var/lib/docker-service/state}"
: "${DISK_ALERT_PERCENT:=90}"
: "${CERT_ALERT_DAYS:=10}"
export NOTIFY_FILE

# Osobny tunel Cloudflare tylko do panelu (opcja --panel-tunnel).
: "${PANEL_CONF_DIR:=/etc/docker-panel}"
: "${PANEL_UNIT:=docker-panel}"
: "${PANEL_TUNNEL_DIR:=/opt/dks-panel-tunnel}"
readonly PANEL_TUNNEL_NAME="dks-panel-tunnel"

# Prywatny rejestr obrazów (opcja --registry).
: "${REGISTRY_IMAGE:=registry:3}"
: "${HTPASSWD_IMAGE:=httpd:2-alpine}"

# Pula, z której każda grupa kontenerów dostaje własną podsieć /24. Musi być /16.
: "${SUBNET_POOL:=10.210.0.0/16}"

# Pula portów na 127.0.0.1, przez które HAProxy z hosta łączy się z kontenerami.
: "${LOCAL_PORT_MIN:=20000}"
: "${LOCAL_PORT_MAX:=29999}"

# system = $ALIAS_FILE_SYSTEM; user = ~/.bashrc.d/docker-aliases użytkownika sudo
: "${ALIAS_SCOPE:=system}"
: "${ALIAS_FILE_SYSTEM:=/etc/profile.d/docker-aliases.sh}"

# ============================================================================
# STAN
# ============================================================================
readonly MANAGED_HEADER="# Zarządzane przez docker-service. Nie edytuj ręcznie."
readonly HOSTS_BEGIN="# BEGIN docker-service hosts"
readonly HOSTS_END="# END docker-service hosts"
readonly META_NAME=".service.conf"
# Konto z CLOUDFLARE_TOKEN_FILE, używane, gdy nie podano nazwy.
readonly CF_DEFAULT="domyslne"
readonly STOPPED_NAME=".stopped"
readonly COMMON_NAME="00-docker-common"
readonly EXIT_NOT_RUNNING=3
readonly EXIT_NO_CERT=4
readonly EXIT_NO_DNS=5
readonly EXIT_NO_REMOTE=6
readonly NET_LABEL_GROUP="docker-service.group"
readonly NET_LABEL_LINK="docker-service.link"
readonly NET_LABEL_KEEP="docker-service.keep"

ACTION="deploy"
NAME="" IMAGE="" MODE="" FQDN="" PORT="" EXT_PORT="" LOCAL_PORT="" PROTO=""
RESTART="" ALIAS_NAME="" SHELL_KIND="" VOLUME_OWNER="" ENV_FILE=""
VOLUMES=()
ADD_VOLUMES=()
DETACH_VOLUMES=()
ENV_VARS=()
LINKS=()
LINK_PAIR="" LINK_A="" LINK_B=""
GROUP="" NETWORK="" SUBNET="" TLS="" CLOUDFLARE="" ALIAS_SCOPE_ARG="" ALIAS_USER="${SUDO_USER:-}"
ASSUME_YES=0 KEEP_DATA=0 NO_ALIAS=0 PORCELAIN=0 REGISTRY=0 AUTO_VOLUMES=0 BACKUP_FIRST=0 LIVE=0
PINNED="" PREVIOUS_IMAGE="" RESTORE_ID="" RESTORED_NEW=0 BACKUP_STOPPED="" TUNNEL_SWITCH="" DOCKER_USER=""
PANEL_DOMAIN="" ACCESS_TEAM="" ACCESS_AUD=""
ACCESS_EMAILS=()
MEMORY="" CPUS=""

WORK_DIR="" STAGE_DIR="" BACKUP_FILE=""
IS_NEW=1
ROLLBACK_ARMED=0
CREATED_DIRS=()
EXCLUDE_NAME=""
PREV_EXT_PORT="" PREV_GROUP="" PREV_FQDN="" PREV_CLOUDFLARE="" PREV_CF_ACCOUNT="" CF_ACCOUNT="" CF_EMAIL="" PREV_MODE="" PREV_IMAGE=""
CREATED_NETWORK="" STACK_URL=""

# ============================================================================
# NARZĘDZIA
# ============================================================================
log()  { printf '[INFO] %s\n' "$*" >&2; }
warn() { printf '[UWAGA] %s\n' "$*" >&2; }
err()  { printf '[BŁĄD] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

is_interactive() { [[ -t 0 && -t 2 ]]; }

on_error() {
  local code=$1 line=$2
  # W podpowłoce $(...) błąd obsługuje wywołujący; nieobsłużony i tak zgłosi się wyżej.
  [[ $BASH_SUBSHELL -eq 0 ]] || return 0
  err "Nieoczekiwany błąd (kod $code) w linii $line."
}

on_exit() {
  local code=$?
  trap - EXIT ERR
  set +e
  if [[ -n "$BACKUP_STOPPED" ]]; then compose "$BACKUP_STOPPED" start >&2; fi
  if [[ $code -ne 0 && $ROLLBACK_ARMED -eq 1 ]]; then
    rollback_deploy
  fi
  [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]] && rm -rf "$WORK_DIR"
  [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]] && rm -rf "$STAGE_DIR"
  exit "$code"
}

usage() {
  sed "s/^  docker-service /  ${0##*/} /" <<'EOF'
Użycie:
  docker-service [opcje]                 utworzenie lub aktualizacja usługi
  docker-service --remove NAZWA          usunięcie usługi razem z danymi
  docker-service --start|--stop|--restart NAZWA
  docker-service --apply-env NAZWA       nowa treść .env ze standardowego wejścia
  docker-service --list
  docker-service --ports [--porcelain]   zajęte porty i kto ich używa
  docker-service --networks              lista sieci
  docker-service --link A:B              powiąż usługi, --unlink A:B usuwa powiązanie
  docker-service --links                 lista powiązań
  docker-service --network-create GRUPA [--subnet CIDR]
  docker-service --network-remove GRUPA
  docker-service --registry DOMENA       prywatny rejestr obrazów z hasłem i HTTPS
  docker-service --registry-gc           zwolnienie miejsca po usuniętych obrazach
  docker-service --setup-haproxy-certs   podepnij certyfikaty dks w HAProxy przed nginx
  docker-service --renew-certs           odnowienie certyfikatów (robi to timer)

Istniejące zestawy Compose i kontenery spoza dks:
  docker-service --discover              co działa na serwerze poza dks
  docker-service --adopt NAZWA [--url ADRES]   pokaż w panelu; niczego nie przenosi ani nie zatrzymuje
  docker-service --unadopt NAZWA         ukryj w panelu; zestaw działa dalej

Kopie i aktualizacje:
  docker-service --backup NAZWA [--live] kopia danych (na chwilę zatrzymuje usługę)
  docker-service --backup-all            kopia wszystkich usług
  docker-service --backups               lista kopii
  docker-service --restore NAZWA --from ID   przywrócenie danych, także usuniętej usługi
  docker-service --update NAZWA [--image OBRAZ] [--backup-first]
  docker-service --rollback NAZWA        powrót do poprzedniej wersji obrazu

Powiadomienia:
  docker-service --check                 sprawdź usługi, certyfikaty i dysk
  docker-service --notify-config         ustawienia w JSON ze standardowego wejścia
  docker-service --notify-test           wyślij wiadomość próbną

Dostęp do Dockera na serwerze (daje uprawnienia roota):
  docker-service --docker-users          kto należy do grupy docker
  docker-service --docker-user-add KONTO | --docker-user-remove KONTO

Cloudflare (tokeny ze standardowego wejścia, puste usuwa):
  docker-service --cloudflare-token [--cf-account KONTO]   zapisz token API po sprawdzeniu
                 globalny klucz API wymaga --cf-email ADRES i potwierdzenia (--yes)
  docker-service --cloudflare-accounts   konta i ich domeny
  docker-service --tunnel-token          zapisz token tunelu
  docker-service --tunnel on|off         włącz lub wyłącz tunel

Panel przez tunel Cloudflare (token tunelu ze standardowego wejścia):
  docker-service --panel-tunnel DOMENA --access-team ZESPOL --access-aud AUD
                 --access-email ADRES [--access-email ...]
  docker-service --panel-tunnel off      zostaje samo wejście przez SSH

Bez wymaganych opcji skrypt pyta o nie w terminalu.

Usługa:
  -n, --name NAZWA            małe litery, cyfry, - i _
  -i, --image OBRAZ           np. nginx:alpine, postgres:16
  -m, --mode subdomain|port|internal
                              przez domenę, przez port albo bez dostępu z zewnątrz
  -d, --domain FQDN           domena (tryb subdomain)
  -e, --external-port PORT    port zewnętrzny HAProxy (tryb port)
  -p, --port PORT             port wewnętrzny kontenera
      --proto tcp|http        protokół w trybie port (domyślnie tcp)
  -v, --volume NAZWA:/SCIEZKA[:ro]   można powtarzać (domyślnie data:/data)
      --add-volume NAZWA:/SCIEZKA[:ro]   dołącz wolumen do istniejącej usługi
      --detach-volume NAZWA   odepnij wolumen; dane zostają na dysku
      --auto-volumes          dodaj wolumeny zadeklarowane w obrazie
      --volume-owner UID:GID  właściciel katalogów wolumenów
      --env KLUCZ=WARTOSC     można powtarzać
      --env-file PLIK         plik kopiowany do /opt/NAZWA/.env
      --memory 512m|2g        limit pamięci (0 usuwa limit)
      --cpus 1.5              limit rdzeni procesora (0 usuwa limit)
      --restart-policy P      no|always|on-failure|unless-stopped (domyślnie)

Sieć (domyślnie każda usługa jest osobną grupą z własną podsiecią):
  -g, --group GRUPA           usługi z tej samej grupy widzą się po nazwach
      --subnet CIDR           podsieć nowej grupy, np. 10.50.1.0/24
      --network SIEC          istniejąca sieć Dockera zamiast sieci grupy

HTTPS i Cloudflare (tryb subdomain):
      --tls                   certyfikat Let's Encrypt dla domeny
      --cloudflare            prawdziwe IP klienta przy ruchu przez Cloudflare
      --no-cloudflare
      --cf-account KONTO      konto Cloudflare tej usługi (domyślnie auto: dobrane po domenie)

Alias:
      --alias NAZWA           inna nazwa aliasu niż nazwa usługi
      --shell auto|bash|sh    powłoka w kontenerze (domyślnie auto)
      --alias-scope system|user
      --no-alias              bez aliasu

Usuwanie:
      --keep-data             zostaw katalogi wolumenów i .env
  -y, --yes                   bez pytania o potwierdzenie

  -h, --help
EOF
}

require_root() {
  [[ "$(id -u)" -eq 0 ]] || die "Uruchom skrypt przez sudo lub jako root."
}

require_commands() {
  local cmd
  for cmd in docker awk mktemp flock; do
    command -v "$cmd" >/dev/null 2>&1 || die "Brak polecenia: $cmd"
  done
  docker compose version >/dev/null 2>&1 || die "Brak Docker Compose v2 (docker compose)."
  docker info >/dev/null 2>&1 || die "Demon Dockera nie odpowiada."
}

acquire_lock() {
  mkdir -p "$(dirname "$LOCK_FILE")"
  exec 9>"$LOCK_FILE"
  flock -w 60 9 || die "Inna instancja docker-service trwa zbyt długo ($LOCK_FILE)."
}

make_work_dir() { WORK_DIR="$(mktemp -d)"; }

# write_file ŚCIEŻKA TRYB < treść   (podmiana atomowa)
write_file() {
  local path=$1 mode=$2 tmp
  tmp="$(mktemp "$(dirname "$path")/.tmp.XXXXXX")" || return 1
  if cat >"$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$path"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# ============================================================================
# WALIDACJA
# ============================================================================
valid_name() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{1,62}$ && "$1" != "$COMMON_NAME" ]]
}

valid_image() {
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/:@-]*$ ]]
}

valid_mode() { [[ "$1" == "subdomain" || "$1" == "port" || "$1" == "internal" ]]; }

valid_port() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 ))
}

valid_fqdn() {
  local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
  [[ ${#1} -le 253 && "$1" =~ ^${label}(\.${label})+$ ]]
}

valid_volume() {
  local re='^[a-zA-Z0-9][a-zA-Z0-9_.-]*:(/[a-zA-Z0-9_./@+-]+)(:ro|:rw)?$'
  [[ "$1" =~ $re ]] || return 1
  [[ "$1" != *".."* && "${1%%:*}" != "compose.yaml" ]]
}

valid_network() { [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && ! "$1" =~ ^(host|none|bridge)$ ]]; }

valid_subnet() {
  local re='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$' i
  [[ "$1" =~ $re ]] || return 1
  for i in 1 2 3 4; do (( 10#${BASH_REMATCH[$i]} <= 255 )) || return 1; done
  (( 10#${BASH_REMATCH[5]} >= 8 && 10#${BASH_REMATCH[5]} <= 29 ))
}

# Mniej niż 16 MB nie wystarcza praktycznie żadnemu obrazowi.
valid_memory() {
  [[ "$1" =~ ^([1-9][0-9]{0,6})([mg])$ ]] && [[ "${BASH_REMATCH[2]}" == "g" || ${BASH_REMATCH[1]} -ge 16 ]]
}

valid_cpus() { [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,2})?$ && ! "$1" =~ ^0*(\.0*)?$ ]]; }

valid_env_pair() {
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= && "$1" != *$'\n'* ]]
}

require_name() {
  valid_name "$1" || die "Nieprawidłowa nazwa '$1': 2-63 znaki, małe litery, cyfry, - i _, na początku litera lub cyfra."
}

validate_settings() {
  [[ "$PROXY" == "haproxy" || "$PROXY" == "nginx" ]] || die "PROXY musi mieć wartość haproxy albo nginx."
  [[ "$HAPROXY_RUNTIME" == "host" || "$HAPROXY_RUNTIME" == "container" ]] \
    || die "HAPROXY_RUNTIME musi mieć wartość host albo container."
  [[ "$ALIAS_SCOPE" == "system" || "$ALIAS_SCOPE" == "user" ]] \
    || die "Zakres aliasu musi mieć wartość system albo user."
  if ! valid_subnet "$SUBNET_POOL" || [[ "$SUBNET_POOL" != *.0.0/16 ]]; then
    die "SUBNET_POOL musi mieć postać A.B.0.0/16."
  fi
  if [[ "$PROXY" == "haproxy" && -n "$HAPROXY_CERT_DIR" && -z "$HAPROXY_TLS_CERT" ]]; then
    die "HAPROXY_CERT_DIR wymaga też HAPROXY_TLS_CERT (ten sam katalog widziany przez HAProxy)."
  fi
}

validate_network_params() {
  if [[ -n "$NETWORK" ]]; then
    [[ -z "$SUBNET" ]] || die "--subnet działa tylko z grupą, nie z --network."
    valid_network "$NETWORK" || die "Nieprawidłowa nazwa sieci: '$NETWORK'"
    docker network inspect "$NETWORK" >/dev/null 2>&1 || die "Sieć '$NETWORK' nie istnieje."
  else
    valid_name "$GROUP" || die "Nieprawidłowa nazwa grupy: '$GROUP'"
  fi
  if [[ -n "$SUBNET" ]]; then
    valid_subnet "$SUBNET" || die "Nieprawidłowa podsieć: '$SUBNET' (np. 10.50.1.0/24)"
  fi
}

validate_tls_params() {
  if [[ "$MODE" != "subdomain" ]]; then
    [[ "$TLS" != "1" && "$CLOUDFLARE" != "1" ]] || die "--tls i --cloudflare działają tylko w trybie subdomain."
  fi
  [[ "$TLS" == "1" ]] || return 0
  if [[ "$PROXY" == "nginx" ]]; then
    require_upstream_certs
  else
    [[ "$HAPROXY_RUNTIME" == "container" && -z "$HAPROXY_FRONTEND" && -n "$HAPROXY_CERT_DIR" ]] \
      || die "--tls wymaga HAProxy w kontenerze z ustawieniami z haproxy/docker-service.conf."
  fi
  [[ -n "$CERTBOT_EMAIL" ]] || has_cert "$FQDN" || die "Ustaw CERTBOT_EMAIL w $CONFIG_FILE (adres konta Let's Encrypt)."
}

validate_params() {
  local vol seen=" " paths=" " path pair
  valid_image "$IMAGE" || die "Nieprawidłowa nazwa obrazu: '$IMAGE'"
  valid_mode "$MODE" || die "Tryb musi mieć wartość subdomain, port albo internal."
  if [[ "$MODE" != "internal" || -n "$PORT" ]]; then
    valid_port "$PORT" || die "Nieprawidłowy port kontenera: '$PORT'"
  fi
  if [[ "$MODE" == "subdomain" ]]; then
    valid_fqdn "$FQDN" || die "Nieprawidłowa domena: '$FQDN'"
  elif [[ "$MODE" == "port" ]]; then
    valid_port "$EXT_PORT" || die "Nieprawidłowy port zewnętrzny: '$EXT_PORT'"
    [[ "$PROTO" == "tcp" || "$PROTO" == "http" ]] || die "--proto musi mieć wartość tcp albo http."
  fi
  [[ "$RESTART" =~ ^(no|always|on-failure|unless-stopped)$ ]] || die "Nieprawidłowa polityka restartu: '$RESTART'"
  [[ "$SHELL_KIND" =~ ^(auto|bash|sh)$ ]] || die "--shell musi mieć wartość auto, bash albo sh."
  [[ -z "$VOLUME_OWNER" || "$VOLUME_OWNER" =~ ^[0-9]+:[0-9]+$ ]] || die "--volume-owner ma format UID:GID."
  for vol in ${VOLUMES[@]+"${VOLUMES[@]}"}; do
    valid_volume "$vol" || die "Nieprawidłowy wolumen '$vol' (format nazwa:/sciezka[:ro])."
    [[ "$seen" != *" ${vol%%:*} "* ]] || die "Powtórzona nazwa wolumenu: ${vol%%:*}"
    seen+="${vol%%:*} "
    path="${vol#*:}" path="${path%:r[ow]}"
    [[ "$paths" != *" $path "* ]] || die "Dwa wolumeny mają tę samą ścieżkę w kontenerze: $path"
    paths+="$path "
  done
  for pair in ${ENV_VARS[@]+"${ENV_VARS[@]}"}; do
    valid_env_pair "$pair" || die "Nieprawidłowa zmienna '${pair%%=*}' (format KLUCZ=WARTOSC, bez nowych linii)."
  done
  [[ -z "$MEMORY" ]] || valid_memory "$MEMORY" || die "Nieprawidłowy limit pamięci: '$MEMORY' (np. 512m, 2g, co najmniej 16m)."
  [[ -z "$CPUS" ]] || valid_cpus "$CPUS" || die "Nieprawidłowy limit procesora: '$CPUS' (np. 0.5 albo 2)."
  validate_network_params
  validate_tls_params
  [[ -z "$ENV_FILE" || -r "$ENV_FILE" ]] || die "Nie mogę odczytać pliku: $ENV_FILE"
  if [[ -n "$ALIAS_NAME" ]]; then
    valid_name "$ALIAS_NAME" || die "Nieprawidłowa nazwa aliasu: '$ALIAS_NAME'"
  fi
}

# ============================================================================
# ARGUMENTY I TRYB INTERAKTYWNY
# ============================================================================
parse_args() {
  local opt
  while [[ $# -gt 0 ]]; do
    opt=$1
    if [[ "$opt" == --*=* && "$opt" != --env=* ]]; then
      shift
      set -- "${opt%%=*}" "${opt#*=}" "$@"
      opt=$1
    elif [[ "$opt" == --env=* ]]; then
      shift
      set -- --env "${opt#--env=}" "$@"
      opt=$1
    fi
    case "$opt" in
      -h|--help) usage; exit 0 ;;
      -y|--yes) ASSUME_YES=1; shift; continue ;;
      --keep-data) KEEP_DATA=1; shift; continue ;;
      --no-alias) NO_ALIAS=1; shift; continue ;;
      --auto-volumes) AUTO_VOLUMES=1; shift; continue ;;
      --backup-first) BACKUP_FIRST=1; shift; continue ;;
      --live) LIVE=1; shift; continue ;;
      --tls) TLS=1; shift; continue ;;
      --cloudflare) CLOUDFLARE=1; shift; continue ;;
      --no-cloudflare) CLOUDFLARE=0; shift; continue ;;
      --porcelain) PORCELAIN=1; shift; continue ;;
      --list|--ports|--networks|--links|--discover|--setup-haproxy-certs|--check|--notify-config|--notify-test|--docker-users|--backups|--backup-all|--cloudflare-accounts|--cloudflare-token|--tunnel-token|--renew-certs|--registry-gc) ACTION="${opt#--}"; shift; continue ;;
    esac
    [[ $# -ge 2 ]] || die "Nieznana opcja lub brak wartości: $opt (zobacz --help)"
    case "$opt" in
      -n|--name) NAME=$2 ;;
      -i|--image) IMAGE=$2 ;;
      -m|--mode) MODE=$2 ;;
      -d|--domain) FQDN="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" ;;
      -e|--external-port) EXT_PORT=$2 ;;
      -p|--port) PORT=$2 ;;
      --proto) PROTO=$2 ;;
      -v|--volume) VOLUMES+=("$2") ;;
      --volume-owner) VOLUME_OWNER=$2 ;;
      --add-volume) ADD_VOLUMES+=("$2") ;;
      --detach-volume) DETACH_VOLUMES+=("$2") ;;
      --env) ENV_VARS+=("$2") ;;
      --env-file) ENV_FILE=$2 ;;
      --restart-policy) RESTART=$2 ;;
      --memory) MEMORY=$2 ;;
      --cpus) CPUS=$2 ;;
      --alias) ALIAS_NAME=$2 ;;
      --shell) SHELL_KIND=$2 ;;
      --alias-scope) ALIAS_SCOPE=$2 ALIAS_SCOPE_ARG=$2 ;;
      -g|--group) GROUP=$2 ;;
      --network) NETWORK=$2 ;;
      --subnet) SUBNET=$2 ;;
      --registry) ACTION="registry" FQDN="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" ;;
      --from) RESTORE_ID=$2 ;;
      --url) STACK_URL=$2 ;;
      --docker-user-add|--docker-user-remove) ACTION="${opt#--}"; DOCKER_USER=$2 ;;
      --cf-account) CF_ACCOUNT=$2 ;;
      --cf-email) CF_EMAIL=$2 ;;
      --panel-tunnel) ACTION="panel-tunnel" PANEL_DOMAIN="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" ;;
      --access-team) ACCESS_TEAM="${2%.cloudflareaccess.com}" ;;
      --access-aud) ACCESS_AUD=$2 ;;
      --access-email) ACCESS_EMAILS+=("$2") ;;
      --tunnel) ACTION="tunnel" TUNNEL_SWITCH=$2 ;;
      --link|--unlink) ACTION="${opt#--}"; LINK_PAIR=$2 ;;
      --network-create|--network-remove) ACTION="${opt#--}"; GROUP=$2 ;;
      --adopt|--unadopt|--remove|--start|--stop|--restart|--apply-env|--backup|--restore|--update|--rollback) ACTION="${opt#--}"; NAME=$2 ;;
      *) die "Nieznana opcja: $opt (zobacz --help)" ;;
    esac
    shift 2
  done
  [[ -z "$GROUP" || -z "$NETWORK" ]] || die "Podaj --group albo --network, nie oba."
}

# ask ZMIENNA "pytanie" "domyślna" funkcja_walidująca
ask() {
  local var=$1 question=$2 default=$3 check=$4 answer
  while true; do
    if [[ -n "$default" ]]; then
      read -r -p "$question [$default]: " answer || die "Przerwano."
    else
      read -r -p "$question: " answer || die "Przerwano."
    fi
    answer="${answer:-$default}"
    if "$check" "$answer"; then
      printf -v "$var" '%s' "$answer"
      return 0
    fi
    warn "Nieprawidłowa wartość: '$answer'"
  done
}

# need ZMIENNA "--opcja" "pytanie" "domyślna" funkcja_walidująca
need() {
  local var=$1 flag=$2
  [[ -z "${!var}" ]] || return 0
  is_interactive || die "Brak wymaganej opcji $flag."
  ask "$var" "$3" "$4" "$5"
}

prompt_volumes() {
  local answer
  while true; do
    read -r -p "Wolumen nazwa:/sciezka (Enter kończy): " answer || die "Przerwano."
    [[ -n "$answer" ]] || break
    if valid_volume "$answer"; then VOLUMES+=("$answer"); else warn "Nieprawidłowy format: '$answer'"; fi
  done
  if [[ ${#VOLUMES[@]} -eq 0 && $AUTO_VOLUMES -eq 0 ]]; then
    read -r -p "Dodać wolumeny zadeklarowane w obrazie? Bez tego powstanie data:/data [t/N]: " answer || die "Przerwano."
    if [[ "$answer" == [tTyY]* ]]; then AUTO_VOLUMES=1; fi
  fi
}

# --auto-volumes: do podanych wolumenów dodaje ścieżki, które obraz deklaruje jako VOLUME.
detect_volumes() {
  local path volume entry used=" " paths=" " found=0
  if [[ $AUTO_VOLUMES -eq 0 ]]; then
    # Istniejąca usługa może świadomie nie mieć wolumenów.
    [[ ${#VOLUMES[@]} -gt 0 || $IS_NEW -eq 0 ]] || VOLUMES=("data:/data")
    return 0
  fi
  for entry in ${VOLUMES[@]+"${VOLUMES[@]}"}; do
    used+="${entry%%:*} "
    path="${entry#*:}"
    paths+="${path%:r[ow]} "
  done
  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    log "Pobieram obraz $IMAGE"
    docker pull "$IMAGE" >&2 || die "Nie udało się pobrać obrazu $IMAGE."
  fi
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    found=1
    if [[ "$paths" == *" $path "* ]]; then continue; fi
    # Nazwa katalogu to ostatni człon ścieżki, a gdy jest zajęta, cała ścieżka.
    volume="${path##*/}"
    if [[ "$used" == *" $volume "* ]]; then volume="$(printf '%s' "${path#/}" | tr '/' '-')"; fi
    if ! valid_volume "$volume:$path"; then
      warn "Pomijam wolumen obrazu o nietypowej ścieżce: $path"
      continue
    fi
    used+="$volume "
    VOLUMES+=("$volume:$path")
  done < <(docker image inspect -f '{{range $path, $_ := .Config.Volumes}}{{println $path}}{{end}}' "$IMAGE")
  if [[ $found -eq 0 ]]; then log "Obraz nie deklaruje wolumenów."; fi
  if [[ ${#VOLUMES[@]} -eq 0 ]]; then VOLUMES=("data:/data"); fi
  log "Wolumeny: ${VOLUMES[*]}"
}

# Najpierw odpina, potem dodaje, więc ta sama nazwa może dostać nową ścieżkę.
change_volumes() {
  local name entry kept
  [[ ${#ADD_VOLUMES[@]} -gt 0 || ${#DETACH_VOLUMES[@]} -gt 0 ]] || return 0
  [[ $IS_NEW -eq 0 ]] || die "--add-volume i --detach-volume dotyczą istniejącej usługi. Przy nowej użyj --volume."
  for name in ${DETACH_VOLUMES[@]+"${DETACH_VOLUMES[@]}"}; do
    kept=()
    for entry in ${VOLUMES[@]+"${VOLUMES[@]}"}; do
      if [[ "${entry%%:*}" != "$name" ]]; then kept+=("$entry"); fi
    done
    [[ ${#kept[@]} -lt ${#VOLUMES[@]} ]] || die "Usługa nie ma wolumenu '$name'."
    VOLUMES=(${kept[@]+"${kept[@]}"})
  done
  VOLUMES+=(${ADD_VOLUMES[@]+"${ADD_VOLUMES[@]}"})
}

collect_params() {
  # Wolumeny pytamy tylko wtedy, gdy użytkownik i tak odpowiada na pytania.
  local asked=0
  if [[ -z "$IMAGE" || -z "$MODE" || ( -z "$PORT" && "$MODE" != "internal" ) ]]; then asked=1; fi
  need IMAGE --image "Obraz Docker" "" valid_image
  need MODE --mode "Dostęp (subdomain/port/internal)" "subdomain" valid_mode
  valid_mode "$MODE" || die "Tryb musi mieć wartość subdomain, port albo internal."
  if [[ "$MODE" == "subdomain" ]]; then
    need FQDN --domain "Domena (FQDN)" "" valid_fqdn
    EXT_PORT="" PROTO="http"
  elif [[ "$MODE" == "internal" ]]; then
    FQDN="" EXT_PORT="" PROTO=""
  else
    need EXT_PORT --external-port "Port zewnętrzny HAProxy" "" valid_port
    FQDN="" PROTO="${PROTO:-tcp}"
  fi
  [[ "$MODE" == "internal" ]] || need PORT --port "Port wewnętrzny kontenera" "" valid_port
  if [[ ${#VOLUMES[@]} -eq 0 && $asked -eq 1 ]]; then prompt_volumes; fi
  if [[ -z "$GROUP" && -z "$NETWORK" ]]; then
    GROUP="$NAME"
    if [[ $asked -eq 1 && $IS_NEW -eq 1 ]] && is_interactive; then
      ask GROUP "Grupa (wspólna podsieć)" "$NAME" valid_name
    fi
  fi
  if [[ "$MEMORY" == "0" ]]; then MEMORY=""; fi
  if [[ "$CPUS" == "0" ]]; then CPUS=""; fi
  TLS="${TLS:-0}" CLOUDFLARE="${CLOUDFLARE:-0}"
  if [[ "$CF_ACCOUNT" == "auto" ]]; then CF_ACCOUNT=""; fi
  RESTART="${RESTART:-unless-stopped}"
  SHELL_KIND="${SHELL_KIND:-auto}"
}

# ============================================================================
# METADANE USŁUGI (/opt/<nazwa>/.service.conf)
# ============================================================================
service_dir()  { printf '%s/%s' "$BASE_DIR" "$1"; }
compose_file() { printf '%s/%s/compose.yaml' "$BASE_DIR" "$1"; }
meta_file()    { printf '%s/%s/%s' "$BASE_DIR" "$1" "$META_NAME"; }

meta_get() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "$2="* ]]; then
      printf '%s\n' "${line#*=}"
      return 0
    fi
  done <"$1"
}

require_service() {
  require_name "$1"
  [[ -f "$(meta_file "$1")" ]] || die "Usługa '$1' nie istnieje albo nie została utworzona tym skryptem."
}

# Przy aktualizacji opcje niepodane w wywołaniu biorą wartości z poprzedniego.
load_existing() {
  local meta line old_mode
  meta="$(meta_file "$NAME")"
  if [[ ! -f "$meta" ]]; then
    ensure_dir_is_ours
    return 0
  fi
  IS_NEW=0
  old_mode="$(meta_get "$meta" MODE)"
  PREV_IMAGE="$(meta_get "$meta" IMAGE)"
  PREV_MODE="$old_mode"
  PREVIOUS_IMAGE="$(meta_get "$meta" PREVIOUS_IMAGE)"
  # Podanie obrazu kończy przypięcie do poprzedniej wersji.
  if [[ -z "$IMAGE" ]]; then PINNED="$(meta_get "$meta" PINNED)"; fi
  IMAGE="${IMAGE:-$PREV_IMAGE}"
  MODE="${MODE:-$old_mode}"
  PORT="${PORT:-$(meta_get "$meta" PORT)}"
  FQDN="${FQDN:-$(meta_get "$meta" FQDN)}"
  EXT_PORT="${EXT_PORT:-$(meta_get "$meta" EXT_PORT)}"
  if [[ "$old_mode" == "port" ]]; then PROTO="${PROTO:-$(meta_get "$meta" PROTO)}"; fi
  LOCAL_PORT="$(meta_get "$meta" LOCAL_PORT)"
  RESTART="${RESTART:-$(meta_get "$meta" RESTART)}"
  SHELL_KIND="${SHELL_KIND:-$(meta_get "$meta" SHELL)}"
  MEMORY="${MEMORY:-$(meta_get "$meta" MEMORY)}"
  CPUS="${CPUS:-$(meta_get "$meta" CPUS)}"
  ALIAS_NAME="${ALIAS_NAME:-$(meta_get "$meta" ALIAS)}"
  # Usługa utworzona z --no-alias pozostaje bez aliasu.
  if [[ -z "$ALIAS_NAME" ]]; then NO_ALIAS=1; fi
  load_alias_owner "$meta"
  PREV_EXT_PORT="$(meta_get "$meta" EXT_PORT)"
  PREV_FQDN="$(meta_get "$meta" FQDN)"
  while IFS= read -r line; do
    if [[ "$line" == LINK=* ]]; then LINKS+=("${line#LINK=}"); fi
  done <"$meta"
  PREV_GROUP="$(meta_get "$meta" GROUP)"
  PREV_CLOUDFLARE="$(meta_get "$meta" CLOUDFLARE)"
  PREV_CF_ACCOUNT="$(meta_get "$meta" CF_ACCOUNT)"
  # Nowa domena może należeć do innego konta, więc wtedy dobieramy je od nowa.
  if [[ -z "$CF_ACCOUNT" && "$FQDN" == "$(meta_get "$meta" FQDN)" ]]; then CF_ACCOUNT="$PREV_CF_ACCOUNT"; fi
  if [[ -z "$GROUP" && -z "$NETWORK" ]]; then
    GROUP="$PREV_GROUP"
    NETWORK="$(meta_get "$meta" NETWORK)"
  fi
  # Zmiana trybu na port wyłącza ustawienia zależne od domeny.
  if [[ "$MODE" == "subdomain" ]]; then
    TLS="${TLS:-$(meta_get "$meta" TLS)}"
    CLOUDFLARE="${CLOUDFLARE:-$(meta_get "$meta" CLOUDFLARE)}"
  fi
  if [[ ${#VOLUMES[@]} -eq 0 ]]; then
    while IFS= read -r line; do
      if [[ "$line" == VOLUME=* ]]; then VOLUMES+=("${line#VOLUME=}"); fi
    done <"$meta"
  fi
}

# Panel działa bez SUDO_USER, więc właściciel aliasu jest zapisany przy usłudze.
load_alias_owner() {
  local scope
  ALIAS_USER="${ALIAS_USER:-$(meta_get "$1" ALIAS_USER)}"
  scope="$(meta_get "$1" ALIAS_SCOPE)"
  if [[ -z "$ALIAS_SCOPE_ARG" && -n "$scope" ]]; then ALIAS_SCOPE="$scope"; fi
}

ensure_dir_is_ours() {
  local dir
  dir="$(service_dir "$NAME")"
  [[ -e "$dir" ]] || return 0
  [[ -f "$dir/.service.removed" ]] && return 0
  [[ -d "$dir" && -z "$(ls -A "$dir")" ]] && return 0
  die "$dir już istnieje i nie należy do docker-service. Wybierz inną nazwę."
}

write_meta() {
  local vol link
  {
    printf 'NAME=%s\nIMAGE=%s\nMODE=%s\nFQDN=%s\n' "$NAME" "$IMAGE" "$MODE" "$FQDN"
    printf 'EXT_PORT=%s\nPORT=%s\nLOCAL_PORT=%s\n' "$EXT_PORT" "$PORT" "$LOCAL_PORT"
    printf 'PROTO=%s\nRESTART=%s\nSHELL=%s\nALIAS=%s\n' "$PROTO" "$RESTART" "$SHELL_KIND" "$ALIAS_NAME"
    printf 'ALIAS_SCOPE=%s\nALIAS_USER=%s\n' "$ALIAS_SCOPE" "$ALIAS_USER"
    printf 'MEMORY=%s\nCPUS=%s\n' "$MEMORY" "$CPUS"
    printf 'PINNED=%s\nPREVIOUS_IMAGE=%s\n' "$PINNED" "$PREVIOUS_IMAGE"
    printf 'GROUP=%s\nNETWORK=%s\nTLS=%s\nCLOUDFLARE=%s\nCF_ACCOUNT=%s\n' "$GROUP" "$NETWORK" "$TLS" "$CLOUDFLARE" "$CF_ACCOUNT"
    for vol in ${VOLUMES[@]+"${VOLUMES[@]}"}; do printf 'VOLUME=%s\n' "$vol"; done
    for link in ${LINKS[@]+"${LINKS[@]}"}; do printf 'LINK=%s\n' "$link"; done
  } | write_file "$(meta_file "$NAME")" 644
}

# other_service_with KLUCZ WARTOŚĆ -> nazwa innej usługi z tą wartością
other_service_with() {
  local meta
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    [[ "$(meta_get "$meta" NAME)" != "$NAME" ]] || continue
    if [[ "$(meta_get "$meta" "$1")" == "$2" ]]; then
      meta_get "$meta" NAME
      return 0
    fi
  done
}

# ============================================================================
# PORTY I KOLIZJE
# ============================================================================
port_listening() {
  command -v ss >/dev/null 2>&1 || return 1
  [[ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]]
}

allocate_local_port() {
  local p
  if [[ "$HAPROXY_RUNTIME" != "host" || "$MODE" == "internal" || ( "$PROXY" == "nginx" && "$MODE" != "subdomain" ) ]]; then
    LOCAL_PORT=""
    return 0
  fi
  [[ -z "$LOCAL_PORT" ]] || return 0
  for (( p = LOCAL_PORT_MIN; p <= LOCAL_PORT_MAX; p++ )); do
    if [[ -z "$(other_service_with LOCAL_PORT "$p")" ]] && ! port_listening "$p"; then
      LOCAL_PORT=$p
      return 0
    fi
  done
  die "Brak wolnego portu w puli $LOCAL_PORT_MIN-$LOCAL_PORT_MAX."
}

# Czy port strony (80 lub 443) trzyma już program inny niż nasz HAProxy?
web_port_blocked() {
  if [[ "$HAPROXY_RUNTIME" == "container" ]]; then
    ! docker port "$HAPROXY_CONTAINER" "$1/tcp" >/dev/null 2>&1 || return 1
  elif grep -Eq "^[[:space:]]*bind[[:space:]].*:$1([[:space:]]|\$)" "$HAPROXY_CONFD/$COMMON_NAME.cfg" 2>/dev/null; then
    return 1
  fi
  port_listening "$1"
}

port_owner() {
  ss -Hltnp "sport = :$1" 2>/dev/null | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -n 1
}

require_web_port() {
  ! foreign_bind "$1" || die "HAProxy ma już frontend na porcie $1. Wpisz jego nazwę jako HAPROXY_FRONTEND w $CONFIG_FILE."
  ! web_port_blocked "$1" \
    || die "Port $1 zajmuje już inny program ($(port_owner "$1")). Jeśli to nginx, ustaw PROXY=nginx w $CONFIG_FILE. Nic nie zmieniono."
}

# Reguły hdr(host) działają tylko w trybie HTTP.
require_http_frontend() {
  if awk -v fe="$HAPROXY_FRONTEND" '
    /^[ \t]*(global|defaults|frontend|backend|listen)([ \t]|$)/ { inside = ($1 == "frontend" && $2 == fe) }
    inside && $1 == "mode" && $2 == "tcp" { found = 1 }
    END { exit !found }' "$HAPROXY_CFG"; then
    die "Frontend '$HAPROXY_FRONTEND' działa w trybie tcp i nie rozróżnia domen. Jeśli za nim stoi nginx, ustaw PROXY=nginx w $CONFIG_FILE."
  fi
}

# Czy port jest już zajęty przez konfigurację HAProxy spoza docker-service?
foreign_bind() {
  local file
  for file in "$HAPROXY_CFG" "$HAPROXY_CONFD"/*.cfg; do
    [[ -f "$file" ]] || continue
    if [[ "$file" != "$HAPROXY_CFG" ]] && is_managed_file "$file"; then continue; fi
    if grep -Eq "^[[:space:]]*(bind|listen|frontend)[[:space:]].*:$1([[:space:],]|\$)" "$file"; then
      return 0
    fi
  done
  return 1
}

check_conflicts() {
  local other project
  if [[ "$MODE" == "subdomain" ]]; then
    other="$(other_service_with FQDN "$FQDN")"
    [[ -z "$other" ]] || die "Domena $FQDN jest już używana przez usługę '$other'."
    if [[ "$PROXY" == "nginx" ]]; then
      require_free_server_name
    elif [[ -n "$HAPROXY_FRONTEND" ]]; then
      require_http_frontend
    else
      require_web_port "$HTTP_PORT"
      if [[ -n "$HAPROXY_TLS_CERT" ]]; then require_web_port "$HTTPS_PORT"; fi
    fi
  elif [[ "$MODE" == "port" ]]; then
    other="$(other_service_with EXT_PORT "$EXT_PORT")"
    [[ -z "$other" ]] || die "Port $EXT_PORT jest już używany przez usługę '$other'."
    if [[ "$EXT_PORT" == "$HTTP_PORT" || "$EXT_PORT" == "$HTTPS_PORT" ]]; then
      die "Port $EXT_PORT jest zarezerwowany dla trybu subdomain."
    fi
    other="$(other_service_with LOCAL_PORT "$EXT_PORT")"
    [[ -z "$other" ]] || die "Port $EXT_PORT jest portem lokalnym usługi '$other'."
    [[ "$PROXY" == "nginx" ]] || ! foreign_bind "$EXT_PORT" || die "Port $EXT_PORT jest już używany w konfiguracji HAProxy."
    if [[ "$HAPROXY_RUNTIME" == "host" && "$EXT_PORT" != "$PREV_EXT_PORT" ]] && port_listening "$EXT_PORT"; then
      die "Port $EXT_PORT jest zajęty przez inny proces."
    fi
    if [[ "$HAPROXY_RUNTIME" == "container" ]] && ! docker port "$HAPROXY_CONTAINER" "$EXT_PORT/tcp" >/dev/null 2>&1; then
      if haproxy_compose_managed; then
        ! port_listening "$EXT_PORT" || die "Port $EXT_PORT jest zajęty przez inny proces."
      else
        die "Kontener '$HAPROXY_CONTAINER' nie publikuje portu $EXT_PORT. Dopisz go do ports w pliku Compose HAProxy, uruchom docker compose up -d i spróbuj ponownie."
      fi
    fi
  fi

  if [[ "$PROXY" == "haproxy" && "$MODE" == "internal" && "$(service_network)" == "$DOCKER_NETWORK" ]]; then
    die "Usługa wewnętrzna nie może należeć do wspólnej sieci $DOCKER_NETWORK."
  fi
  if docker container inspect "$NAME" >/dev/null 2>&1; then
    project="$(docker container inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$NAME" 2>/dev/null || true)"
    [[ "$project" == "$NAME" ]] || die "Kontener '$NAME' już istnieje i nie należy do tej usługi."
  fi

  local cfg="$HAPROXY_CONFD/$NAME.cfg"
  if [[ "$PROXY" == "nginx" ]]; then cfg="$(nginx_file)"; fi
  if [[ -f "$cfg" ]] && ! is_managed_file "$cfg"; then
    die "$cfg już istnieje i nie został utworzony przez docker-service."
  fi
}

# ============================================================================
# KATALOGI, .env I DOCKER COMPOSE
# ============================================================================
# .env usługi trafia do kontenera przez env_file. Dla samego Compose jest wyłączony,
# żeby np. COMPOSE_FILE w .env nie zmieniło działania skryptu.
compose() {
  local name=$1
  shift
  docker compose --env-file /dev/null -p "$name" -f "$(compose_file "$name")" "$@"
}

ensure_network() {
  if ! docker network inspect "$DOCKER_NETWORK" >/dev/null 2>&1; then
    log "Tworzę sieć $DOCKER_NETWORK"
    docker network create "$DOCKER_NETWORK" >/dev/null
  fi
}

group_network() { printf 'grp_%s' "$1"; }

# Sieć usługi poza $DOCKER_NETWORK
service_network() {
  if [[ -n "$NETWORK" ]]; then printf '%s' "$NETWORK"; else group_network "$GROUP"; fi
}

# network_info SIEĆ -> grupa|zachowaj|podsieci|działające kontenery
network_info() {
  docker network inspect -f "{{index .Labels \"$NET_LABEL_GROUP\"}}|{{index .Labels \"$NET_LABEL_KEEP\"}}|{{range .IPAM.Config}}{{.Subnet}} {{end}}|{{range .Containers}}{{.Name}} {{end}}" "$1" 2>/dev/null
}

# Trasa hosta (np. VPN) pokrywająca się z podsiecią odcięłaby jedno z nich.
subnet_routed() {
  command -v ip >/dev/null 2>&1 || return 1
  { ip -4 route show root "$1"; ip -4 route show match "$1"; } 2>/dev/null | grep -Ev '^(default|$)' >/dev/null
}

# create_group_network GRUPA PODSIEĆ ZACHOWAJ(0|1)
create_group_network() {
  local group=$1 subnet=$2 keep=$3 net info existing
  net="$(group_network "$group")"
  if info="$(network_info "$net")"; then
    [[ "${info%%|*}" == "$group" ]] || die "Sieć $net istnieje, ale nie utworzył jej docker-service."
    existing="$(cut -d'|' -f3 <<<"$info")"
    [[ -z "$subnet" || "$existing" == "$subnet " ]] \
      || die "Grupa '$group' ma już podsieć ${existing% }. Usuń jej sieć albo wybierz inną grupę."
    return 0
  fi
  local args=(--label "$NET_LABEL_GROUP=$group")
  if [[ "$keep" == "1" ]]; then args+=(--label "$NET_LABEL_KEEP=1"); fi
  allocate_network "$net" "$subnet" "${args[@]}"
}

# allocate_network SIEĆ PODSIEĆ etykiety...  (pusta podsieć = pierwsza wolna z puli)
allocate_network() {
  local net=$1 subnet=$2 i candidate output args
  shift 2
  args=("$@")
  if [[ -n "$subnet" ]]; then
    ! subnet_routed "$subnet" || die "Podsieć $subnet koliduje z trasą sieciową tego serwera."
    docker network create "${args[@]}" --subnet "$subnet" "$net" >/dev/null || die "Docker odrzucił podsieć $subnet."
    CREATED_NETWORK="$net"
    log "Sieć $net: $subnet"
    return 0
  fi
  for (( i = 0; i <= 255; i++ )); do
    candidate="${SUBNET_POOL%.0.0/16}.$i.0/24"
    if subnet_routed "$candidate"; then continue; fi
    if output="$(docker network create "${args[@]}" --subnet "$candidate" "$net" 2>&1)"; then
      CREATED_NETWORK="$net"
      log "Sieć $net: $candidate"
      return 0
    fi
    [[ "$output" == *[Oo]verlap* ]] || die "Nie udało się utworzyć sieci $net: $output"
  done
  die "Brak wolnej podsieci w puli $SUBNET_POOL. Zmień SUBNET_POOL w $CONFIG_FILE."
}

# Nazwa sieci nie zależy od kolejności, w jakiej podano usługi.
link_network() {
  if [[ "$1" < "$2" ]]; then printf 'lnk_%s.%s' "$1" "$2"; else printf 'lnk_%s.%s' "$2" "$1"; fi
}

ensure_link_network() {
  local net
  net="$(link_network "$1" "$2")"
  docker network inspect "$net" >/dev/null 2>&1 || allocate_network "$net" "" --label "$NET_LABEL_LINK=$1:$2"
}

ensure_service_network() {
  local link
  for link in ${LINKS[@]+"${LINKS[@]}"}; do ensure_link_network "$NAME" "$link"; done
  if [[ -n "$NETWORK" ]]; then return 0; fi
  create_group_network "$GROUP" "$SUBNET" 0
}

# Usuwa sieć grupy, gdy odeszła z niej ostatnia usługa ($NAME nie jest już liczona).
release_group() {
  local group=$1 net info
  [[ -n "$group" ]] || return 0
  net="$(group_network "$group")"
  info="$(network_info "$net")" || return 0
  [[ "$(cut -d'|' -f1,2 <<<"$info")" == "$group|" ]] || return 0
  [[ -z "$(other_service_with GROUP "$group")$(other_service_with NETWORK "$net")" ]] || return 0
  if docker network rm "$net" >/dev/null 2>&1; then
    log "Usunięto pustą sieć $net."
  else
    warn "Sieć $net jest jeszcze używana i została."
  fi
}

create_directories() {
  local dir vol path
  dir="$(service_dir "$NAME")"
  mkdir -p "$dir"
  for vol in ${VOLUMES[@]+"${VOLUMES[@]}"}; do
    path="$dir/${vol%%:*}"
    if [[ ! -d "$path" ]]; then
      mkdir "$path"
      CREATED_DIRS+=("$path")
    fi
    if [[ -n "$VOLUME_OWNER" ]]; then chown "$VOLUME_OWNER" "$path"; fi
  done
}

# Zapis wartości w składni .env Compose; apostrofy wyłączają interpolację $.
env_quote() {
  local value=$1 plain='^[A-Za-z0-9_./:@%+,=-]*$'
  if [[ "$value" =~ $plain ]]; then
    printf '%s' "$value"
    return 0
  fi
  if [[ "$value" == *\\ || "$value" == *"\\'"* ]]; then
    return 1
  fi
  printf "'%s'" "$(printf '%s' "$value" | sed "s/'/\\\\'/g")"
}

env_set() {
  local file=$1 key=${2%%=*} quoted line found=0
  quoted="$(env_quote "${2#*=}")" \
    || die "Wartości $key (ukośnik \\ na końcu lub przed apostrofem) nie da się bezpiecznie zapisać w .env."
  {
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "$key="* ]]; then
        if [[ $found -eq 0 ]]; then printf '%s=%s\n' "$key" "$quoted"; fi
        found=1
      else
        printf '%s\n' "$line"
      fi
    done <"$file"
    if [[ $found -eq 0 ]]; then printf '%s=%s\n' "$key" "$quoted"; fi
  } >"$file.new"
  mv -f "$file.new" "$file"
}

write_env() {
  local target tmp pair
  target="$(service_dir "$NAME")/.env"
  tmp="$WORK_DIR/env"
  (umask 077; : >"$tmp")
  if [[ -n "$ENV_FILE" ]]; then
    tr -d '\r' <"$ENV_FILE" >"$tmp"
  elif [[ -f "$target" ]]; then
    cat "$target" >"$tmp"
  fi
  for pair in ${ENV_VARS[@]+"${ENV_VARS[@]}"}; do env_set "$tmp" "$pair"; done
  write_file "$target" 600 <"$tmp"
}

# nginx łączy się przez port na 127.0.0.1, więc nie potrzebuje sieci wspólnej dla wszystkich usług.
uses_shared_network() { [[ "$PROXY" == "haproxy" && "$MODE" != "internal" ]]; }

# Czy usługa w podanym trybie dostępu ma wpis w HAProxy lub nginx?
needs_proxy() {
  if [[ "$PROXY" == "nginx" ]]; then [[ "$1" == "subdomain" ]]; else [[ -n "$1" && "$1" != "internal" ]]; fi
}

# Poprzedni obraz ma własny tag, bo ten sam tag (np. latest) wskazuje już na nową wersję.
rollback_tag() { printf 'docker-service-rollback:%s' "$NAME"; }
running_image() { if [[ "$PINNED" == "1" ]]; then rollback_tag; else printf '%s' "$IMAGE"; fi; }
container_image_id() { docker container inspect -f '{{.Image}}' "$NAME" 2>/dev/null || true; }

render_compose() {
  local vol link i=0 shared=0
  if uses_shared_network; then shared=1; fi
  cat <<EOF
$MANAGED_HEADER
name: "$NAME"

services:
  "$NAME":
    image: "$(running_image)"
    container_name: "$NAME"
    restart: "$RESTART"
    env_file:
      - .env
EOF
  if [[ -n "$MEMORY" ]]; then printf '    mem_limit: %s\n' "$MEMORY"; fi
  if [[ -n "$CPUS" ]]; then printf '    cpus: %s\n' "$CPUS"; fi
  if [[ ${#VOLUMES[@]} -gt 0 ]]; then printf '    volumes:\n'; fi
  for vol in ${VOLUMES[@]+"${VOLUMES[@]}"}; do printf '      - "./%s"\n' "$vol"; done
  if [[ -n "$LOCAL_PORT" ]]; then
    printf '    ports:\n      - "127.0.0.1:%s:%s"\n' "$LOCAL_PORT" "$PORT"
  elif [[ "$PROXY" == "nginx" && "$MODE" == "port" ]]; then
    # nginx nie pośredniczy w ruchu TCP, więc port publikuje sam Docker.
    printf '    ports:\n      - "%s%s:%s"\n' "$([[ "$BIND_ADDR" == "*" ]] || printf '%s:' "$BIND_ADDR")" "$EXT_PORT" "$PORT"
  fi
  printf '    networks:\n'
  # Usługa wewnętrzna nie wchodzi do sieci wspólnej, więc inne grupy jej nie widzą.
  if [[ $shared -eq 1 ]]; then printf '      - proxy\n'; fi
  if [[ $shared -eq 0 || "$(service_network)" != "$DOCKER_NETWORK" ]]; then printf '      - group\n'; fi
  for link in ${LINKS[@]+"${LINKS[@]}"}; do i=$((i + 1)); printf '      - link%s\n' "$i"; done
  printf '\nnetworks:\n'
  if [[ $shared -eq 1 ]]; then
    printf '  proxy:\n    name: "%s"\n    external: true\n' "$DOCKER_NETWORK"
  fi
  if [[ $shared -eq 0 || "$(service_network)" != "$DOCKER_NETWORK" ]]; then
    printf '  group:\n    name: "%s"\n    external: true\n' "$(service_network)"
  fi
  i=0
  for link in ${LINKS[@]+"${LINKS[@]}"}; do
    i=$((i + 1))
    printf '  link%s:\n    name: "%s"\n    external: true\n' "$i" "$(link_network "$NAME" "$link")"
  done
}

backup_service_files() {
  local dir file
  dir="$(service_dir "$NAME")"
  mkdir "$WORK_DIR/old"
  for file in compose.yaml .env "$META_NAME"; do
    if [[ -f "$dir/$file" ]]; then cp -p "$dir/$file" "$WORK_DIR/old/$file"; fi
  done
}

rollback_deploy() {
  local dir file path
  dir="$(service_dir "$NAME")"
  warn "Wycofuję zmiany usługi '$NAME'."
  if [[ $RESTORED_NEW -eq 1 ]]; then
    # Cały katalog powstał przed chwilą z kopii, która nadal istnieje.
    compose "$NAME" down >&2
    rm -rf "${BASE_DIR:?}/${NAME:?}"
    if [[ -n "$CREATED_NETWORK" ]]; then docker network rm "$CREATED_NETWORK" >/dev/null 2>&1; fi
    return
  fi
  if [[ $IS_NEW -eq 1 ]]; then
    [[ -f "$dir/compose.yaml" ]] && compose "$NAME" down >&2
    rm -f "$dir/compose.yaml" "$dir/$META_NAME"
    if [[ $REGISTRY -eq 1 && " ${CREATED_DIRS[*]:-} " == *" $dir/auth "* ]]; then rm -f "$dir/.credentials"; fi
    # .env sprzed wywołania (po --keep-data) wraca, nowy znika.
    if [[ -f "$WORK_DIR/old/.env" ]]; then cp -p "$WORK_DIR/old/.env" "$dir/.env"; else rm -f "$dir/.env"; fi
    for path in ${CREATED_DIRS[@]+"${CREATED_DIRS[@]}"}; do rm -rf "$path"; done
    rmdir "$dir" 2>/dev/null
  else
    for file in compose.yaml .env "$META_NAME"; do
      [[ -f "$WORK_DIR/old/$file" ]] && cp -p "$WORK_DIR/old/$file" "$dir/$file"
    done
    compose "$NAME" up -d >&2 || err "Nie udało się uruchomić poprzedniej wersji '$NAME'."
  fi
  if [[ -n "$CREATED_NETWORK" ]]; then docker network rm "$CREATED_NETWORK" >/dev/null 2>&1; fi
}

# Zwraca 1, jeśli kontener nie utrzymał się przez kilka sekund.
check_running() {
  local i state restarts
  # Usługa ma od teraz działać, więc jej zatrzymanie jest awarią.
  rm -f "$BASE_DIR/$1/$STOPPED_NAME"
  for i in 1 2 3 4 5; do
    sleep 1
    state="$(docker container inspect -f '{{.State.Status}}' "$1" 2>/dev/null || echo brak)"
    restarts="$(docker container inspect -f '{{.RestartCount}}' "$1" 2>/dev/null || echo 0)"
    if [[ "$state" != "running" || "$restarts" != "0" ]]; then
      warn "Kontener '$1' nie działa stabilnie (stan: $state, restarty: $restarts). Ostatnie logi:"
      docker logs --tail 15 "$1" >&2 2>&1 || true
      return 1
    fi
  done
}

# ============================================================================
# HAPROXY
# ============================================================================
is_managed_file() { [[ "$(head -n 1 "$1" 2>/dev/null)" == "$MANAGED_HEADER" ]]; }

haproxy_validate() {
  if [[ "$HAPROXY_RUNTIME" == "container" ]]; then
    docker exec "$HAPROXY_CONTAINER" haproxy -c -f "$HAPROXY_CONTAINER_CFG" -f "$HAPROXY_CONTAINER_CONFD" >&2
  else
    "$HAPROXY_BIN" -c -f "$HAPROXY_CFG" -f "$HAPROXY_CONFD" >&2
  fi
}

haproxy_preflight() {
  [[ -f "$HAPROXY_CFG" ]] || die "Brak $HAPROXY_CFG. Ustaw HAPROXY_CFG w $CONFIG_FILE."
  mkdir -p "$HAPROXY_CONFD" "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  if [[ "$HAPROXY_RUNTIME" == "container" ]]; then
    docker container inspect -f '{{json .Config.Cmd}} {{json .Args}}' "$HAPROXY_CONTAINER" 2>/dev/null \
      | grep -F -- "$HAPROXY_CONTAINER_CONFD" >/dev/null \
      || die "Kontener '$HAPROXY_CONTAINER' nie istnieje albo nie startuje z '-f $HAPROXY_CONTAINER_CONFD' (zobacz README)."
  else
    command -v "$HAPROXY_BIN" >/dev/null 2>&1 || die "Brak programu $HAPROXY_BIN."
    command -v systemctl >/dev/null 2>&1 || die "Brak systemctl."
    if ! confd_loaded && grep -Eq '^[[:space:]]*CONFIG=' "$HAPROXY_DEFAULTS_FILE" 2>/dev/null; then
      die "$HAPROXY_DEFAULTS_FILE ustawia CONFIG. Dopisz tam: -f $HAPROXY_CONFD i zrestartuj HAProxy."
    fi
  fi
  haproxy_validate || die "Obecna konfiguracja HAProxy zawiera błędy. Popraw ją przed użyciem skryptu."
}

# HAProxy nie ma dyrektywy include; conf.d trzeba przekazać drugim parametrem -f.
confd_loaded() {
  systemctl cat "$HAPROXY_UNIT" 2>/dev/null | grep -Ev '^[[:space:]]*#' | grep -F "$HAPROXY_CONFD" >/dev/null && return 0
  grep -Ev '^[[:space:]]*#' "$HAPROXY_DEFAULTS_FILE" 2>/dev/null | grep -F "$HAPROXY_CONFD" >/dev/null
}

# render_host_rules acl|redirect|route
render_host_rules() {
  local meta name fqdn
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)"
    if [[ "$name" == "$EXCLUDE_NAME" || "$(meta_get "$meta" MODE)" != "subdomain" ]]; then continue; fi
    fqdn="$(meta_get "$meta" FQDN)"
    case "$1" in
      acl) printf '    acl host_%s hdr(host),field(1,:) -i -m str %s\n' "$name" "$fqdn" ;;
      route) printf '    use_backend bk_%s if host_%s\n' "$name" "$name" ;;
      redirect)
        [[ -f "$HAPROXY_CERT_DIR/$fqdn.pem" ]] || continue
        printf '    http-request redirect scheme https code 301 if host_%s !{ ssl_fc } !acme' "$name"
        # Cloudflare i tunel mogą łączyć się po HTTP, choć klient używa HTTPS.
        if [[ "$(meta_get "$meta" CLOUDFLARE)" == "1" ]]; then
          printf ' !{ hdr(X-Forwarded-Proto) -i https }'
        fi
        printf '\n' ;;
    esac
  done
}

render_common() {
  local rules
  printf '%s\n' "$MANAGED_HEADER"
  if [[ "$HAPROXY_RUNTIME" == "container" ]]; then
    cat <<'EOF'

resolvers docker_dns
    nameserver dns 127.0.0.11:53
    resolve_retries 3
    timeout resolve 1s
    timeout retry 1s
    hold valid 10s
EOF
  fi
  [[ -z "$HAPROXY_FRONTEND" ]] || return 0
  rules="$(render_host_rules route)"
  if [[ -z "$rules" ]] && { foreign_bind "$HTTP_PORT" || web_port_blocked "$HTTP_PORT"; }; then return 0; fi

  printf '\nfrontend docker_http\n    bind %s:%s\n' "$BIND_ADDR" "$HTTP_PORT"
  if [[ -n "$HAPROXY_TLS_CERT" ]]; then
    # strict-sni pozwala wystartować, zanim w katalogu pojawi się pierwszy certyfikat.
    printf '    bind %s:%s ssl crt %s%s alpn h2,http/1.1\n' "$BIND_ADDR" "$HTTPS_PORT" "$HAPROXY_TLS_CERT" \
      "${HAPROXY_CERT_DIR:+ strict-sni}"
  fi
  printf '    mode http\n    option httplog\n'
  render_host_rules acl
  if [[ -n "$HAPROXY_CERT_DIR" ]]; then
    printf '    acl acme path_beg /.well-known/acme-challenge/\n'
    render_host_rules redirect
    if [[ "$HAPROXY_RUNTIME" == "container" ]]; then printf '    use_backend bk_acme if acme\n'; fi
  elif [[ -n "$HAPROXY_TLS_CERT" ]]; then
    printf '    http-request redirect scheme https code 301 unless { ssl_fc }\n'
  fi
  if [[ -n "$rules" ]]; then printf '%s\n' "$rules"; fi

  if [[ -n "$HAPROXY_CERT_DIR" && "$HAPROXY_RUNTIME" == "container" ]]; then
    printf '\nbackend bk_acme\n    mode http\n'
    printf '    server acme %s:80 resolvers docker_dns init-addr last,libc,none\n' "$ACME_CONTAINER"
  fi
}

# set-src zmienia wynik src, dlatego from_cf zapisujemy wcześniej w zmiennej.
render_cloudflare_rules() {
  cat <<EOF
    http-request set-var(txn.from_cf) bool(true) if { src -f $CLOUDFLARE_IPS_HAPROXY }
    acl from_cf var(txn.from_cf) -m bool
    http-request del-header CF-Connecting-IP unless from_cf
    http-request del-header X-Forwarded-For
    http-request set-src req.hdr(CF-Connecting-IP) if from_cf { req.hdr(CF-Connecting-IP) -m found }
EOF
}

write_cloudflare_ips() {
  [[ "$CLOUDFLARE" == "1" && ! -f "$CLOUDFLARE_IPS_FILE" ]] || return 0
  write_file "$CLOUDFLARE_IPS_FILE" 644 <<EOF
# Adresy Cloudflare (stan na 28.12.2026). Aktualna lista: https://www.cloudflare.com/ips/
173.245.48.0/20
103.21.244.0/22
103.22.200.0/22
103.31.4.0/22
141.101.64.0/18
108.162.192.0/18
190.93.240.0/20
188.114.96.0/20
197.234.240.0/22
198.41.128.0/17
162.158.0.0/15
104.16.0.0/13
104.24.0.0/14
172.64.0.0/13
131.0.72.0/22
2400:cb00::/32
2606:4700::/32
2803:f800::/32
2405:b500::/32
2405:8100::/32
2a06:98c0::/29
2c0f:f248::/32
# Kontener cloudflared (tunel)
$CLOUDFLARED_IP
EOF
}

render_service_cfg() {
  local server
  if [[ "$HAPROXY_RUNTIME" == "container" ]]; then
    server="$NAME:$PORT check resolvers docker_dns init-addr last,libc,none"
  else
    server="127.0.0.1:$LOCAL_PORT check"
  fi
  printf '%s\n' "$MANAGED_HEADER"
  if [[ "$MODE" == "port" ]]; then
    printf '\nfrontend ft_%s\n    bind %s:%s\n    mode %s\n' "$NAME" "$BIND_ADDR" "$EXT_PORT" "$PROTO"
    if [[ "$PROTO" == "tcp" ]]; then
      printf '    option tcplog\n    timeout client 1h\n'
    else
      printf '    option httplog\n'
    fi
    printf '    default_backend bk_%s\n' "$NAME"
  fi
  printf '\nbackend bk_%s\n    mode %s\n' "$NAME" "$PROTO"
  if [[ "$PROTO" == "tcp" ]]; then
    printf '    timeout server 1h\n'
  else
    printf '    option forwardfor\n'
    if [[ "$CLOUDFLARE" == "1" ]]; then render_cloudflare_rules; fi
    printf '    http-request set-header X-Forwarded-Proto https if { ssl_fc }\n'
    printf '    http-request set-header X-Forwarded-Proto http unless { ssl_fc }%s\n' \
      "$([[ "$CLOUDFLARE" != "1" ]] || printf ' || from_cf { hdr(X-Forwarded-Proto) -i https }')"
  fi
  printf '    server %s %s\n' "$NAME" "$server"
}

# Aktualizuje blok reguł w istniejącym frontendzie z $HAPROXY_CFG
# (a gdy HAPROXY_FRONTEND jest puste, usuwa blok po wcześniejszym ustawieniu).
update_main_cfg() {
  local out="$WORK_DIR/haproxy.cfg" rules="$WORK_DIR/host-rules"
  { render_host_rules acl; render_host_rules route; } >"$rules" || return 1
  awk -v fe="$HAPROXY_FRONTEND" -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" -v rules="$rules" '
    function emit(  l, n) {
      while ((getline l < rules) > 0) { if (!n++) print "    " b; print l }
      if (n) print "    " e
      done = 1; inside = 0
    }
    index($0, b) { skip = 1; next }
    index($0, e) { skip = 0; next }
    skip { next }
    /^[ \t]*(global|defaults|frontend|backend|listen|resolvers|peers|userlist|mailers|program|cache|ring|http-errors|fcgi-app|log-forward|log-profile|crt-store|traces|acme)([ \t]|$)/ {
      if (inside) emit()
      if (fe != "" && $1 == "frontend" && $2 == fe) inside = 1
    }
    { print }
    END { if (inside) emit(); if (fe != "" && !done) exit 4 }
  ' "$HAPROXY_CFG" >"$out" || { err "Nie znaleziono frontendu '$HAPROXY_FRONTEND' w $HAPROXY_CFG."; return 1; }
  cmp -s "$out" "$HAPROXY_CFG" || cat "$out" >"$HAPROXY_CFG"
}

# Czy HAProxy pochodzi z haproxy/compose.yaml, więc skrypt może publikować porty?
haproxy_compose_managed() {
  [[ "$HAPROXY_RUNTIME" == "container" && -f "$HAPROXY_COMPOSE_DIR/compose.yaml" ]]
}

ports_file() { printf '%s/compose.override.yaml' "$HAPROXY_COMPOSE_DIR"; }

# Porty wpisane ręcznie w compose.yaml (np. 127.0.0.1:5432:5432) mają pierwszeństwo.
render_ports_override() {
  local meta port rows=""
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    if [[ "$(meta_get "$meta" NAME)" == "$EXCLUDE_NAME" || "$(meta_get "$meta" MODE)" != "port" ]]; then continue; fi
    port="$(meta_get "$meta" EXT_PORT)"
    if grep -Eq "^[[:space:]]*-[[:space:]]*[\"']?([0-9.]+:)?$port:$port([\"'/[:space:]]|\$)" "$HAPROXY_COMPOSE_DIR/compose.yaml"; then continue; fi
    rows+="      - \"$port:$port\""$'\n'
  done
  [[ -n "$rows" ]] || return 0
  printf '%s\nservices:\n  haproxy:\n    ports:\n%s' "$MANAGED_HEADER" "$rows"
}

write_ports_override() {
  local file
  haproxy_compose_managed || return 0
  file="$(ports_file)"
  if [[ -f "$file" ]] && ! is_managed_file "$file"; then
    err "$file nie został utworzony przez docker-service. Przenieś jego treść do compose.yaml."
    return 1
  fi
  render_ports_override >"$WORK_DIR/ports" || return 1
  if [[ -s "$WORK_DIR/ports" ]]; then
    write_file "$file" 644 <"$WORK_DIR/ports"
  else
    rm -f "$file"
  fi
}

# Odtwarza kontener HAProxy z aktualną listą portów. Uruchamiany w jego katalogu,
# żeby Compose wczytał .env (tunel) oraz compose.override.yaml.
haproxy_recreate() {
  (cd "$HAPROXY_COMPOSE_DIR" && docker compose up -d haproxy >&2) || return 1
  sleep 2
  [[ "$(docker container inspect -f '{{.State.Status}}' "$HAPROXY_CONTAINER" 2>/dev/null)" == "running" ]]
}

write_dropin() {
  mkdir -p "$(dirname "$HAPROXY_DROPIN")" || return 1
  printf '%s\n[Service]\nEnvironment="CONFIG=%s -f %s"\n' "$MANAGED_HEADER" "$HAPROXY_CFG" "$HAPROXY_CONFD" \
    | write_file "$HAPROXY_DROPIN" 644 || return 1
  systemctl daemon-reload
}

haproxy_reload() {
  if [[ "${1:-}" == "recreate" ]]; then
    haproxy_recreate
    return
  fi
  if [[ "$HAPROXY_RUNTIME" == "container" ]]; then
    docker kill -s HUP "$HAPROXY_CONTAINER" >/dev/null
  elif [[ "${1:-}" == "restart" ]] || ! systemctl is-active --quiet "$HAPROXY_UNIT"; then
    systemctl restart "$HAPROXY_UNIT"
  else
    systemctl reload "$HAPROXY_UNIT"
  fi || return 1
  if [[ "$HAPROXY_RUNTIME" == "host" ]]; then systemctl is-active --quiet "$HAPROXY_UNIT"; fi
}

haproxy_files() {
  printf '%s\n' "$HAPROXY_CFG" "$HAPROXY_CONFD/$COMMON_NAME.cfg" "$HAPROXY_CONFD/$NAME.cfg" "$HAPROXY_DROPIN"
  if haproxy_compose_managed; then ports_file; echo; fi
}

haproxy_backup() {
  local dir=$1 file
  mkdir -p "$dir" || return 1
  while IFS= read -r file; do
    if [[ -f "$file" ]]; then cp -p "$file" "$dir/${file//\//__}" || return 1; fi
  done < <(haproxy_files)
}

haproxy_restore() {
  local dir=$1 file saved
  while IFS= read -r file; do
    saved="$dir/${file//\//__}"
    if [[ -f "$saved" ]]; then cp -p "$saved" "$file"; else rm -f "$file"; fi
  done < <(haproxy_files)
  if [[ "$HAPROXY_RUNTIME" == "host" ]]; then systemctl daemon-reload || true; fi
}

prune_backups() {
  local old
  # Nazwy kopii zaczynają się od daty, więc porządek alfabetyczny jest chronologiczny.
  for old in $(ls -1 "$BACKUP_DIR" | sort -r | tail -n "+$((BACKUP_KEEP + 1))"); do
    rm -rf "${BACKUP_DIR:?}/$old"
  done
}

haproxy_write() {
  update_main_cfg || return 1
  write_ports_override || return 1
  render_common | write_file "$HAPROXY_CONFD/$COMMON_NAME.cfg" 644 || return 1
  if [[ "$EXCLUDE_NAME" == "$NAME" || "$MODE" == "internal" ]]; then
    rm -f "$HAPROXY_CONFD/$NAME.cfg"
  else
    render_service_cfg | write_file "$HAPROXY_CONFD/$NAME.cfg" 644
  fi
}

# Kopia zapasowa -> zapis -> haproxy -c -> reload; przy błędzie poprzedni stan.
haproxy_apply() {
  local backup how=reload recovery=restart ports_before=""
  backup="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S)-$$-$NAME"
  haproxy_backup "$backup" || { err "Nie udało się utworzyć kopii $backup."; return 1; }

  if haproxy_compose_managed; then ports_before="$(cat "$(ports_file)" 2>/dev/null || true)"; fi
  if ! haproxy_write; then
    haproxy_restore "$backup"
    return 1
  fi
  if ! haproxy_validate; then
    err "Walidacja HAProxy nie powiodła się. Przywracam poprzednią konfigurację."
    haproxy_restore "$backup"
    return 1
  fi
  if [[ "$HAPROXY_RUNTIME" == "host" ]] && ! confd_loaded; then
    log "Dodaję $HAPROXY_CONFD do usługi HAProxy (jednorazowy restart)."
    how=restart
    if ! write_dropin; then
      haproxy_restore "$backup"
      return 1
    fi
  fi
  if haproxy_compose_managed && [[ "$(cat "$(ports_file)" 2>/dev/null || true)" != "$ports_before" ]]; then
    log "Zmieniam porty HAProxy. Wszystkie usługi będą przez chwilę niedostępne."
    how=recreate recovery=recreate
  fi
  if ! haproxy_reload "$how"; then
    err "Przeładowanie HAProxy nie powiodło się. Przywracam poprzednią konfigurację."
    haproxy_restore "$backup"
    haproxy_reload "$recovery" || err "HAProxy nie działa. Sprawdź: docker logs $HAPROXY_CONTAINER albo journalctl -u $HAPROXY_UNIT"
    return 1
  fi
  log "HAProxy przeładowany. Kopia poprzedniej konfiguracji: $backup"
  prune_backups
}

# ============================================================================
# NGINX (PROXY=nginx)
# ============================================================================
nginx_file() { printf '%s/docker-service-%s.conf' "$NGINX_CONFD" "$NAME"; }
nginx_common_file() { printf '%s/docker-service-00-common.conf' "$NGINX_CONFD"; }

nginx_preflight() {
  command -v "$NGINX_BIN" >/dev/null 2>&1 || die "Brak programu $NGINX_BIN."
  [[ -d "$NGINX_CONFD" ]] || die "Brak katalogu $NGINX_CONFD. Ustaw NGINX_CONFD w $CONFIG_FILE."
  mkdir -p "$BACKUP_DIR" "$ACME_WEBROOT" "$HAPROXY_CERT_DIR"
  chmod 700 "$BACKUP_DIR" "$HAPROXY_CERT_DIR"
  "$NGINX_BIN" -t >&2 || die "Obecna konfiguracja nginx zawiera błędy. Popraw ją przed użyciem skryptu."
}

# Dwie strony z tą samą domeną: nginx po cichu użyłby pierwszej.
require_free_server_name() {
  local file
  file="$("$NGINX_BIN" -T 2>/dev/null | awk -v d="$FQDN" -v own="$(nginx_file)" '
    /^# configuration file / { file = $4; sub(/:$/, "", file); next }
    file != own && $1 == "server_name" { for (i = 2; i <= NF; i++) { n = $i; sub(/;$/, "", n); if (n == d && !found) found = file } }
    END { print found }')"
  [[ -z "$file" ]] || die "Domena $FQDN jest już w konfiguracji nginx: $file"
}

nginx_listen() {
  local value
  while IFS= read -r value; do
    if [[ -n "$value" ]]; then printf '    listen %s;\n' "$value"; fi
  done < <(tr ';' '\n' <<<"$1")
}

behind_proxy_protocol() { [[ "$NGINX_HTTPS_LISTEN" == *proxy_protocol* ]]; }

# Za HAProxy adres z proxy_protocol to Cloudflare, a nie odwiedzający. Nagłówkowi
# CF-Connecting-IP wierzymy tylko wtedy, gdy połączenie przyszło z adresów Cloudflare.
nginx_client_variable() {
  if ! behind_proxy_protocol || [[ ! -f "$CLOUDFLARE_IPS_FILE" ]]; then return 0; fi
  printf '\ngeo $proxy_protocol_addr $docker_service_from_cf {\n    default 0;\n'
  grep -Ev '^(#|$)' "$CLOUDFLARE_IPS_FILE" | grep -Fxv "$CLOUDFLARED_IP" | sed 's/.*/    & 1;/'
  cat <<'EOF'
}
map $docker_service_from_cf$http_cf_connecting_ip $docker_service_client {
    ~^1(?<docker_service_cf_ip>[0-9a-fA-F.:]+)$ $docker_service_cf_ip;
    default $proxy_protocol_addr;
}
EOF
}

# nginx_location SCHEMAT [ZMIENNA_Z_ADRESEM]: przekazanie ruchu do kontenera, także WebSocket
nginx_location() {
  local client="${2:-\$remote_addr}"
  cat <<EOF
    location / {
        proxy_pass http://127.0.0.1:$LOCAL_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP $client;
        proxy_set_header X-Forwarded-For $client;
        proxy_set_header X-Forwarded-Proto $1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$docker_service_connection;
        proxy_read_timeout 1h;
EOF
  # Rejestr przyjmuje duże warstwy obrazów, więc nie buforujemy ich na dysku.
  if [[ "$NAME" == "registry" ]]; then printf '        proxy_request_buffering off;\n'; fi
  printf '    }\n'
}

nginx_limits() {
  if [[ "$NAME" == "registry" ]]; then printf '    client_max_body_size 0;\n'; else printf '    client_max_body_size %s;\n' "$NGINX_MAX_BODY"; fi
}

nginx_cloudflare_rules() {
  [[ "$CLOUDFLARE" == "1" ]] || return 0
  # Adres tunelu dotyczy tylko HAProxy w kontenerze.
  grep -Ev '^(#|$)' "$CLOUDFLARE_IPS_FILE" | grep -Fxv "$CLOUDFLARED_IP" | sed 's/.*/    set_real_ip_from &;/'
  printf '    real_ip_header CF-Connecting-IP;\n'
}

render_nginx() {
  local pem="$HAPROXY_CERT_DIR/$FQDN.pem" client=""
  printf '%s\n\nserver {\n' "$MANAGED_HEADER"
  nginx_listen "$NGINX_HTTP_LISTEN"
  printf '    server_name %s;\n' "$FQDN"
  nginx_limits
  nginx_cloudflare_rules
  cat <<EOF
    location ^~ /.well-known/acme-challenge/ {
        default_type text/plain;
        root $ACME_WEBROOT;
    }
EOF
  if [[ "$CLOUDFLARE" == "1" ]]; then
    # Przekierowanie zapętliłoby się, gdy Cloudflare łączy się z serwerem po HTTP.
    nginx_location https
  elif has_cert "$FQDN"; then
    printf '    location / { return 301 https://$host$request_uri; }\n'
  else
    nginx_location http
  fi
  printf '}\n'

  # Cloudflare w trybie Full łączy się po HTTPS także bez naszego certyfikatu; za HAProxy
  # taki ruch trafiłby bez tego bloku do przypadkowej strony.
  has_cert "$FQDN" || { [[ "$CLOUDFLARE" == "1" ]] && ! tls_in_nginx; } || return 0
  printf '\nserver {\n'
  nginx_listen "$NGINX_HTTPS_LISTEN"
  printf '    server_name %s;\n' "$FQDN"
  nginx_limits
  if ! behind_proxy_protocol; then
    nginx_cloudflare_rules
  elif [[ "$CLOUDFLARE" == "1" ]]; then
    client='$docker_service_client'
  fi
  if tls_in_nginx; then
    printf '    ssl_certificate %s;\n    ssl_certificate_key %s;\n    ssl_protocols TLSv1.2 TLSv1.3;\n' "$pem" "$pem"
  elif behind_proxy_protocol; then
    printf '    set_real_ip_from 127.0.0.1;\n    real_ip_header proxy_protocol;\n'
  fi
  nginx_location https "$client"
  printf '}\n'
}

write_nginx() {
  {
    cat <<EOF
$MANAGED_HEADER
map \$http_upgrade \$docker_service_connection {
    default upgrade;
    ''      close;
}
EOF
    nginx_client_variable
  } | write_file "$(nginx_common_file)" 644 || return 1
  if [[ "$EXCLUDE_NAME" == "$NAME" || "$MODE" != "subdomain" ]]; then
    rm -f "$(nginx_file)"
  else
    render_nginx | write_file "$(nginx_file)" 644
  fi
}

nginx_restore() {
  local file saved
  for file in "$(nginx_file)" "$(nginx_common_file)"; do
    saved="$1/${file##*/}"
    if [[ -f "$saved" ]]; then cp -p "$saved" "$file"; else rm -f "$file"; fi
  done
}

nginx_apply() {
  local backup file
  backup="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S)-$$-$NAME"
  mkdir -p "$backup" || return 1
  for file in "$(nginx_file)" "$(nginx_common_file)"; do
    if [[ -f "$file" ]]; then cp -p "$file" "$backup/" || return 1; fi
  done
  if ! { write_nginx && "$NGINX_BIN" -t >&2; }; then
    err "nginx odrzucił konfigurację. Przywracam poprzednią."
    nginx_restore "$backup"
    return 1
  fi
  if ! systemctl reload "$NGINX_UNIT"; then
    err "Przeładowanie nginx nie powiodło się. Przywracam poprzednią konfigurację."
    nginx_restore "$backup"
    systemctl reload "$NGINX_UNIT" || err "nginx nie działa. Sprawdź: journalctl -u $NGINX_UNIT"
    return 1
  fi
  log "nginx przeładowany. Pozostałe strony działają bez przerwy."
  prune_backups
}

tls_in_nginx() { [[ "$NGINX_HTTPS_LISTEN" == *ssl* ]]; }

# Certyfikat kończy się w HAProxy przed nginx: musi ono czytać nasz katalog.
require_upstream_certs() {
  ! tls_in_nginx || return 0
  mkdir -p "$HAPROXY_CERT_DIR"
  chmod 700 "$HAPROXY_CERT_DIR"
  upstream_certs_linked \
    || die "HAProxy przed nginx nie czyta jeszcze certyfikatów dks. Podepnij je raz: docker-service --setup-haproxy-certs"
}

upstream_certs_linked() {
  grep -Eq "^[[:space:]]*bind[[:space:]].*[[:space:]]crt[[:space:]]+${HAPROXY_CERT_DIR%/}/?([[:space:]]|\$)" "$HAPROXY_CFG" 2>/dev/null
}

# Dopisuje katalog certyfikatów do linii bind z portem 443. Pierwszy certyfikat na liście
# jest domyślny, dlatego nasz katalog trafia dopiero za niego.
cmd_setup_haproxy_certs() {
  local backup
  [[ "$PROXY" == "nginx" ]] && ! tls_in_nginx \
    || die "To polecenie jest dla nginx stojącego za HAProxy (PROXY=nginx i NGINX_HTTPS_LISTEN bez ssl)."
  [[ -f "$HAPROXY_CFG" ]] || die "Brak $HAPROXY_CFG."
  if upstream_certs_linked; then log "HAProxy czyta już certyfikaty dks."; return 0; fi
  "$HAPROXY_BIN" -c -f "$HAPROXY_CFG" >&2 || die "Obecna konfiguracja HAProxy zawiera błędy. Nic nie zmieniono."
  mkdir -p "$HAPROXY_CERT_DIR" "$BACKUP_DIR"
  chmod 700 "$HAPROXY_CERT_DIR" "$BACKUP_DIR"

  awk -v dir="${HAPROXY_CERT_DIR%/}/" '
    !done && $1 == "bind" && $2 ~ /:443(,|$)/ && match($0, /[ \t]crt[ \t]+[^ \t]+/) {
      end = RSTART + RLENGTH
      $0 = substr($0, 1, end - 1) " crt " dir substr($0, end)
      done = 1
    }
    { print }
    END { exit !done }' "$HAPROXY_CFG" >"$WORK_DIR/haproxy.cfg" \
    || die "Nie znalazłem w $HAPROXY_CFG linii bind z portem 443 i certyfikatem. Nic nie zmieniono."
  "$HAPROXY_BIN" -c -f "$WORK_DIR/haproxy.cfg" >&2 || die "HAProxy odrzucił zmianę. Nic nie zmieniono."

  backup="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S)-$$-haproxy-certs"
  mkdir "$backup"
  cp -p "$HAPROXY_CFG" "$backup/haproxy.cfg"
  cat "$WORK_DIR/haproxy.cfg" >"$HAPROXY_CFG"
  if ! systemctl reload "$HAPROXY_UNIT"; then
    cat "$backup/haproxy.cfg" >"$HAPROXY_CFG"
    systemctl reload "$HAPROXY_UNIT" || err "HAProxy nie działa. Sprawdź: journalctl -u $HAPROXY_UNIT"
    die "HAProxy nie przeładował się. Poprzednia konfiguracja została przywrócona."
  fi
  log "HAProxy czyta certyfikaty z $HAPROXY_CERT_DIR. Kopia poprzedniej konfiguracji: $backup"
}

# Nowy certyfikat wczytuje HAProxy przed nginx; przeładowanie nie zrywa połączeń.
upstream_reload() {
  ! tls_in_nginx || return 0
  "$HAPROXY_BIN" -c -f "$HAPROXY_CFG" >&2 && systemctl reload "$HAPROXY_UNIT"
}

# ============================================================================
# WYBÓR PROXY
# ============================================================================
proxy_preflight() { if [[ "$PROXY" == "nginx" ]]; then nginx_preflight; else haproxy_preflight; fi; }
proxy_apply() { if [[ "$PROXY" == "nginx" ]]; then nginx_apply; else haproxy_apply; fi; }

# Po odnowieniu certyfikatów
proxy_reload_certs() {
  if [[ "$PROXY" == "nginx" ]]; then
    "$NGINX_BIN" -t >&2 && systemctl reload "$NGINX_UNIT" && upstream_reload
  else
    haproxy_validate && haproxy_reload
  fi
}

# ============================================================================
# API CLOUDFLARE (OPCJONALNE)
# ============================================================================
valid_cf_account() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,30}$ && "$1" != "auto" ]]; }

cf_token_file() {
  if [[ "$1" == "$CF_DEFAULT" ]]; then printf '%s' "$CLOUDFLARE_TOKEN_FILE"; else printf '%s/%s.token' "$CLOUDFLARE_ACCOUNTS_DIR" "$1"; fi
}

cf_account_exists() { [[ -s "$(cf_token_file "$1")" ]]; }

cf_accounts() {
  local file
  if [[ -s "$CLOUDFLARE_TOKEN_FILE" ]]; then printf '%s\n' "$CF_DEFAULT"; fi
  for file in "$CLOUDFLARE_ACCOUNTS_DIR"/*.token; do
    if [[ -s "$file" ]]; then basename "$file" .token; fi
  done
}

cloudflare_token_set() { [[ -n "$(cf_accounts)" ]]; }
cloudflare_token() { tr -d '[:space:]' <"$(cf_token_file "$1")"; }

check_cloudflare_token() {
  local account file
  cloudflare_token_set || return 0
  while IFS= read -r account; do
    file="$(cf_token_file "$account")"
    [[ -z "$(find "$file" -perm +077 2>/dev/null || find "$file" -perm /077)" ]] \
      || die "Token Cloudflare mogą czytać inni użytkownicy. Popraw: chmod 600 $file"
  done < <(cf_accounts)
  command -v python3 >/dev/null 2>&1 || die "Obsługa API Cloudflare wymaga python3."
  [[ -f "$CLOUDFLARE_HELPER" ]] || die "Brak $CLOUDFLARE_HELPER. Uruchom ponownie install.sh."
}

# account_for DOMENA -> konto, które ma tę domenę; pusty wynik, gdy żadne
account_for() {
  local account
  while IFS= read -r account; do
    if cloudflare "$account" check "$1" 2>/dev/null </dev/null; then printf '%s' "$account"; return 0; fi
  done < <(cf_accounts)
}

# Wybrane konto musi mieć domenę usługi. Bez wyboru dobieramy je po domenie.
resolve_cf_account() {
  local code=0
  if [[ "$CLOUDFLARE" != "1" && "$TLS" != "1" ]] || ! cloudflare_token_set; then
    [[ -z "$CF_ACCOUNT" ]] || cf_account_exists "$CF_ACCOUNT" || die "Nie ma konta Cloudflare '$CF_ACCOUNT'. Lista: docker-service --cloudflare-accounts"
    return 0
  fi
  if [[ -z "$CF_ACCOUNT" ]]; then
    CF_ACCOUNT="$(account_for "$FQDN")"
    if [[ -n "$CF_ACCOUNT" ]]; then log "Konto Cloudflare dla $FQDN: $CF_ACCOUNT"; fi
    return 0
  fi
  cf_account_exists "$CF_ACCOUNT" || die "Nie ma konta Cloudflare '$CF_ACCOUNT'. Lista: docker-service --cloudflare-accounts"
  cloudflare "$CF_ACCOUNT" check "$FQDN" || code=$?
  # Kod 2 to pewna odpowiedź „nie ma takiej domeny”; inny błąd może być chwilowy.
  [[ $code -ne 2 ]] || die "Konto Cloudflare '$CF_ACCOUNT' nie ma domeny $FQDN. Wybierz inne albo --cf-account auto. Nic nie zmieniono."
}

# Token tunelu liczy się tylko wtedy, gdy tunel jest włączony w .env HAProxy.
tunnel_token() {
  local env_file="$HAPROXY_COMPOSE_DIR/.env"
  haproxy_compose_managed && [[ -f "$env_file" ]] || return 0
  if [[ "$(meta_get "$env_file" COMPOSE_PROFILES)" == *tunnel* ]]; then meta_get "$env_file" TUNNEL_TOKEN; fi
}

# cloudflare KONTO polecenie domena. Tokeny idą przez środowisko, nie przez argumenty widoczne w ps.
cloudflare() {
  local account=$1
  shift
  CLOUDFLARE_API_TOKEN="$(cloudflare_token "$account")" TUNNEL_TOKEN="$(tunnel_token)" \
    CLOUDFLARE_ORIGIN_IP="$CLOUDFLARE_ORIGIN_IP" python3 -I "$CLOUDFLARE_HELPER" "$@" >&2
}

# cloudflare_ensure DOMENA KONTO
cloudflare_ensure() {
  local account="${2:-$(account_for "$1")}"
  if [[ -z "$account" ]]; then
    err "Żadne zapisane konto Cloudflare nie ma domeny $1."
    return 1
  fi
  cloudflare "$account" ensure "$1"
}

# cloudflare_release DOMENA KONTO
cloudflare_release() {
  local account=${2:-}
  [[ -n "$1" ]] && cloudflare_token_set || return 0
  if [[ -z "$account" ]]; then account="$(account_for "$1")"; fi
  if [[ -z "$account" ]] || ! cf_account_exists "$account" || ! cloudflare "$account" remove "$1"; then
    warn "Nie udało się usunąć wpisów Cloudflare dla $1. Usuń je w panelu Cloudflare."
  fi
}

# cloudflare_sync_all [KONTO]: odświeża wpisy usług z --cloudflare, np. po włączeniu tunelu.
cloudflare_sync_all() {
  local meta domain account failed=0
  cloudflare_token_set || return 0
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" && "$(meta_get "$meta" CLOUDFLARE)" == "1" ]] || continue
    domain="$(meta_get "$meta" FQDN)" account="$(meta_get "$meta" CF_ACCOUNT)"
    if [[ -n "${1:-}" ]]; then
      if [[ -z "$account" ]]; then account="$(account_for "$domain")"; fi
      [[ "$account" == "$1" ]] || continue
    fi
    cloudflare_ensure "$domain" "$account" \
      || { warn "Nie ustawiono wpisów Cloudflare dla $domain."; failed=1; }
  done
  return "$failed"
}

read_token() { tr -d '[:space:]'; }

cf_domains_file() { printf '%s/%s.domains' "$CLOUDFLARE_ACCOUNTS_DIR" "$1"; }

cmd_cloudflare_accounts() {
  local account
  cf_accounts | while IFS= read -r account; do
    printf '%-20s %s\n' "$account" "$(CLOUDFLARE_API_TOKEN="$(cloudflare_token "$account")" python3 -I "$CLOUDFLARE_HELPER" zones 2>&1 </dev/null)"
  done
}

# Globalny klucz przyjmujemy dopiero po ostrzeżeniu i wyraźnej zgodzie.
accept_global_key() {
  local answer
  warn "To globalny klucz API. Daje pełną władzę nad całym kontem Cloudflare: wszystkimi domenami, DNS, pocztą i płatnościami."
  warn "Kto przejmie ten serwer, przejmie też konto. Bezpieczniejszy jest osobny token: My Profile, API Tokens, Create Token."
  [[ "$CF_EMAIL" =~ ^[^@[:space:]:]+@[^@[:space:]:]+\.[^@[:space:]:]+$ ]] || die "Globalny klucz wymaga e-maila konta: --cf-email ADRES. Nic nie zapisano."
  [[ $ASSUME_YES -eq 0 ]] || return 0
  # Klucz zajął standardowe wejście, więc o zgodę pytamy wprost terminal.
  if ! { : </dev/tty; } 2>/dev/null; then die "Potwierdź użycie globalnego klucza opcją --yes. Nic nie zapisano."; fi
  read -r -p "Zapisać mimo to? Wpisz TAK: " answer </dev/tty || die "Przerwano."
  [[ "$answer" == "TAK" ]] || die "Anulowano. Nic nie zapisano."
}

certbot_credentials() {
  local secret
  secret="$(cloudflare_token "$1")"
  if [[ "$secret" == *:* ]]; then
    printf 'dns_cloudflare_email = %s\ndns_cloudflare_api_key = %s\n' "${secret%:*}" "${secret##*:}"
  else
    printf 'dns_cloudflare_api_token = %s\n' "$secret"
  fi
}

cmd_cloudflare_token() {
  local token account="${CF_ACCOUNT:-$CF_DEFAULT}" user domains
  valid_cf_account "$account" || die "Nazwa konta: małe litery, cyfry i -, najwyżej 31 znaków."
  token="$(read_token)"
  if [[ -z "$token" ]]; then
    user="$(other_service_with CF_ACCOUNT "$account")"
    [[ -z "$user" ]] || die "Konta '$account' używa usługa '$user'. Najpierw zmień jej konto albo wyłącz Cloudflare."
    rm -f "$(cf_token_file "$account")" "$(cf_domains_file "$account")" "$CERTBOT_CLOUDFLARE_DIR/$account.ini"
    if [[ "$account" == "$CF_DEFAULT" ]]; then rm -f "$CERTBOT_CLOUDFLARE_INI"; fi
    log "Usunięto konto Cloudflare '$account'. Istniejące rekordy DNS zostały bez zmian."
    return 0
  fi
  if [[ "$token" =~ ^[0-9a-f]{37}$ ]]; then
    accept_global_key
    token="$CF_EMAIL:$token"
  else
    [[ "$token" =~ ^[A-Za-z0-9_-]{20,200}$ ]] || die "To nie wygląda na token ani klucz API Cloudflare."
  fi
  # Sprawdzamy nowy token, zanim zastąpi działający.
  domains="$(CLOUDFLARE_API_TOKEN="$token" python3 -I "$CLOUDFLARE_HELPER" zones)" || die "Token nie został zapisany."
  mkdir -p "$CLOUDFLARE_ACCOUNTS_DIR"
  chmod 700 "$CLOUDFLARE_ACCOUNTS_DIR"
  printf '%s\n' "$token" | write_file "$(cf_token_file "$account")" 600
  printf '%s\n' "${domains#Domeny: }" | write_file "$(cf_domains_file "$account")" 600
  log "Token konta Cloudflare '$account' zapisany. $domains"
  cloudflare_sync_all "$account" || exit "$EXIT_NO_DNS"
}

# set_haproxy_env KLUCZ WARTOŚĆ: zmienia .env HAProxy, a pusta wartość usuwa wpis.
set_haproxy_env() {
  local file="$HAPROXY_COMPOSE_DIR/.env"
  (umask 077; { [[ ! -f "$file" ]] || grep -Ev "^#?$1=" "$file" || true; } >"$WORK_DIR/haproxy.env")
  if [[ -n "$2" ]]; then printf '%s=%s\n' "$1" "$2" >>"$WORK_DIR/haproxy.env"; fi
  write_file "$file" 600 <"$WORK_DIR/haproxy.env"
}

haproxy_env() { [[ ! -f "$HAPROXY_COMPOSE_DIR/.env" ]] || meta_get "$HAPROXY_COMPOSE_DIR/.env" "$1"; }

require_tunnel_support() {
  haproxy_compose_managed || die "Tunel wymaga HAProxy w kontenerze (install.sh --haproxy-container)."
}

cmd_tunnel_token() {
  local token
  require_tunnel_support
  token="$(read_token)"
  if [[ -z "$token" ]]; then
    [[ -z "$(tunnel_token)" ]] || die "Najpierw wyłącz tunel."
    set_haproxy_env TUNNEL_TOKEN ""
    log "Usunięto token tunelu."
    return 0
  fi
  TUNNEL_TOKEN="$token" CLOUDFLARE_API_TOKEN=x python3 -I "$CLOUDFLARE_HELPER" tunnel-check >&2 \
    || die "To nie jest token tunelu Cloudflare."
  set_haproxy_env TUNNEL_TOKEN "$token"
  log "Token tunelu zapisany."
  if [[ -n "$(tunnel_token)" ]]; then start_tunnel; fi
}

# Dotyka tylko kontenera cloudflared; HAProxy i usługi działają bez przerwy.
start_tunnel() {
  (cd "$HAPROXY_COMPOSE_DIR" && docker compose up -d cloudflared >&2) || die "Nie udało się uruchomić cloudflared."
  check_running cloudflared || exit "$EXIT_NOT_RUNNING"
  log "Tunel działa."
  cloudflare_sync_all || exit "$EXIT_NO_DNS"
}

cmd_tunnel() {
  local code=0
  require_tunnel_support
  case "$TUNNEL_SWITCH" in
    on)
      [[ -n "$(haproxy_env TUNNEL_TOKEN)" ]] || die "Najpierw zapisz token tunelu."
      set_haproxy_env COMPOSE_PROFILES tunnel
      start_tunnel ;;
    off)
      set_haproxy_env COMPOSE_PROFILES ""
      # Najpierw DNS wraca na adres serwera, dopiero potem znika tunel.
      cloudflare_sync_all || code=$?
      (cd "$HAPROXY_COMPOSE_DIR" && docker compose --profile tunnel rm -sf cloudflared >&2) || die "Nie udało się zatrzymać cloudflared."
      log "Tunel wyłączony. Porty 80 i 443 muszą być teraz otwarte."
      [[ $code -eq 0 ]] || exit "$EXIT_NO_DNS" ;;
    *) die "Użycie: --tunnel on|off" ;;
  esac
}

# ============================================================================
# TUNEL DO PANELU
# ============================================================================
panel_setting() { [[ ! -f "$PANEL_CONF_DIR/panel.env" ]] || meta_get "$PANEL_CONF_DIR/panel.env" "$1"; }

# Zastępuje ustawienia tunelu w panel.env; pozostałe wiersze zostają.
write_panel_env() {
  { [[ ! -f "$PANEL_CONF_DIR/panel.env" ]] \
      || grep -Ev '^(PANEL_DOMAIN|ACCESS_TEAM|ACCESS_AUD|ACCESS_EMAILS)=' "$PANEL_CONF_DIR/panel.env" || true
    if [[ -n "${1:-}" ]]; then
      printf 'PANEL_DOMAIN=%s\nACCESS_TEAM=%s\nACCESS_AUD=%s\nACCESS_EMAILS=%s\n' \
        "$PANEL_DOMAIN" "$ACCESS_TEAM" "$ACCESS_AUD" "$1"
    fi
  } >"$WORK_DIR/panel.env"
  write_file "$PANEL_CONF_DIR/panel.env" 600 <"$WORK_DIR/panel.env"
}

panel_port() { local port; port="$(panel_setting PANEL_PORT)"; printf '%s' "${port:-9180}"; }

# panel_status [DOMENA] -> kod odpowiedzi panelu na żądanie bez tokenu Access
panel_status() {
  python3 -I - "$(panel_port)" "${1:-127.0.0.1}" <<'EOF'
import http.client, sys, time
for _ in range(20):
    try:
        connection = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=5)
        connection.request("GET", "/", headers={"Host": sys.argv[2]})
        print(connection.getresponse().status)
        break
    except OSError:
        time.sleep(0.5)
else:
    print("brak")
EOF
}

panel_cloudflare() {
  local account
  cloudflare_token_set || return 0
  account="$(account_for "$2")"
  [[ -n "$account" ]] || { err "Żadne zapisane konto Cloudflare nie ma domeny $2."; return 1; }
  CLOUDFLARE_API_TOKEN="$(cloudflare_token "$account")" TUNNEL_TOKEN="$(meta_get "$PANEL_TUNNEL_DIR/.env" TUNNEL_TOKEN)" \
    CLOUDFLARE_TUNNEL_SERVICE="http://127.0.0.1:$(panel_port)" python3 -I "$CLOUDFLARE_HELPER" "$1" "$2" >&2
}

panel_tunnel_compose() {
  # Sieć hosta, bo panel słucha tylko na 127.0.0.1. cloudflared nie otwiera żadnego portu na zewnątrz.
  cat <<EOF
$MANAGED_HEADER
name: $PANEL_TUNNEL_NAME

services:
  cloudflared:
    image: cloudflare/cloudflared:latest
    container_name: $PANEL_TUNNEL_NAME
    restart: unless-stopped
    network_mode: host
    command: ["tunnel", "--no-autoupdate", "run"]
    environment:
      TUNNEL_TOKEN: \${TUNNEL_TOKEN:?}
EOF
}

panel_tunnel_down() {
  if [[ -f "$PANEL_TUNNEL_DIR/compose.yaml" ]]; then
    (cd "$PANEL_TUNNEL_DIR" && docker compose down >&2) || return 1
  fi
}

panel_tunnel_off() {
  local domain
  domain="$(panel_setting PANEL_DOMAIN)"
  [[ -n "$domain" || -d "$PANEL_TUNNEL_DIR" ]] || { log "Tunel do panelu nie jest ustawiony."; return 0; }
  # Najpierw znika tunel, a dopiero potem ustawienia, które go pilnują.
  panel_tunnel_down || die "Nie udało się zatrzymać tunelu do panelu. Nic więcej nie zmieniono."
  if [[ -n "$domain" && -f "$PANEL_TUNNEL_DIR/.env" ]]; then
    panel_cloudflare remove "$domain" || warn "Usuń ręcznie w Cloudflare wpisy domeny $domain."
  fi
  rm -rf "${PANEL_TUNNEL_DIR:?}"
  write_panel_env ""
  systemctl restart "$PANEL_UNIT" || die "Panel nie wstał. Sprawdź: journalctl -u $PANEL_UNIT"
  log "Tunel do panelu usunięty. Zostaje wejście przez SSH. Aplikację Access usuń w Cloudflare."
}

cmd_panel_tunnel() {
  local token emails email status code=0
  [[ -d "$PANEL_CONF_DIR" ]] || die "Panel nie jest zainstalowany (install.sh)."
  if [[ "$PANEL_DOMAIN" == "off" ]]; then panel_tunnel_off; return 0; fi

  valid_fqdn "$PANEL_DOMAIN" || die "Nieprawidłowa domena panelu: '$PANEL_DOMAIN'"
  [[ "$ACCESS_TEAM" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "Podaj --access-team: nazwę przed .cloudflareaccess.com"
  [[ "$ACCESS_AUD" =~ ^[0-9a-f]{64}$ ]] || die "Podaj --access-aud: 64 znaki z ustawień aplikacji Access."
  [[ ${#ACCESS_EMAILS[@]} -gt 0 ]] || die "Podaj co najmniej jeden --access-email. Bez listy nikt by nie wszedł."
  for email in "${ACCESS_EMAILS[@]}"; do
    [[ "$email" =~ ^[^@[:space:],]+@[^@[:space:],]+\.[^@[:space:],]+$ ]] || die "Nieprawidłowy adres e-mail: '$email'"
  done
  emails="$(IFS=,; printf '%s' "${ACCESS_EMAILS[*]}")"
  check_cloudflare_token
  command -v python3 >/dev/null 2>&1 || die "Brak python3."

  if [[ -t 0 ]]; then
    read -r -s -p "Token tunelu (nie pojawi się na ekranie, Enter zostawia zapisany): " token || die "Przerwano."
    printf '\n' >&2
  else
    token="$(read_token)"
  fi
  if [[ -z "$token" && -f "$PANEL_TUNNEL_DIR/.env" ]]; then token="$(meta_get "$PANEL_TUNNEL_DIR/.env" TUNNEL_TOKEN)"; fi
  TUNNEL_TOKEN="$token" CLOUDFLARE_API_TOKEN=x python3 -I "$CLOUDFLARE_HELPER" tunnel-check >&2 \
    || die "To nie jest token tunelu Cloudflare. Nic nie zmieniono."

  # Tunel rusza dopiero, gdy panel udowodni, że bez Cloudflare Access odmawia.
  panel_tunnel_down || die "Nie udało się zatrzymać poprzedniego tunelu."
  write_panel_env "$emails"
  systemctl restart "$PANEL_UNIT" || die "Panel nie wstał. Tunel nie został włączony."
  status="$(panel_status "$PANEL_DOMAIN")"
  [[ "$status" == "403" ]] \
    || die "Panel nie odrzucił wejścia bez Cloudflare Access (odpowiedź: $status). Tunel nie został włączony."

  mkdir -p "$PANEL_TUNNEL_DIR"
  chmod 700 "$PANEL_TUNNEL_DIR"
  panel_tunnel_compose | write_file "$PANEL_TUNNEL_DIR/compose.yaml" 644
  printf 'TUNNEL_TOKEN=%s\n' "$token" | write_file "$PANEL_TUNNEL_DIR/.env" 600
  (cd "$PANEL_TUNNEL_DIR" && docker compose up -d >&2) || die "Nie udało się uruchomić tunelu."
  check_running "$PANEL_TUNNEL_NAME" || exit "$EXIT_NOT_RUNNING"
  if cloudflare_token_set; then
    panel_cloudflare ensure "$PANEL_DOMAIN" || code=$?
  else
    log "W Cloudflare ustaw trasę tunelu: $PANEL_DOMAIN -> http://127.0.0.1:$(panel_port)"
  fi
  log "Panel: https://$PANEL_DOMAIN (tylko: $emails). Awaryjnie nadal przez tunel SSH."
  [[ $code -eq 0 ]] || { warn "Tunel działa, ale trasę lub DNS ustaw ręcznie w Cloudflare."; exit "$EXIT_NO_DNS"; }
}

# ============================================================================
# CERTYFIKATY (CERTBOT)
# ============================================================================
certbot() {
  local image="$CERTBOT_IMAGE" extra=() account
  mkdir -p "$CERTBOT_DIR" "$ACME_WEBROOT"
  if cloudflare_token_set; then
    # Ten obraz ma też zwykłą metodę webroot, więc obsłuży wszystkie certyfikaty.
    image="$CERTBOT_CLOUDFLARE_IMAGE"
    mkdir -p "$CERTBOT_CLOUDFLARE_DIR" && chmod 700 "$CERTBOT_CLOUDFLARE_DIR" || return 1
    while IFS= read -r account; do
      certbot_credentials "$account" | write_file "$CERTBOT_CLOUDFLARE_DIR/$account.ini" 600 || return 1
    done < <(cf_accounts)
    extra=(-v "$CERTBOT_CLOUDFLARE_DIR:/cloudflare:ro")
    # Certyfikaty sprzed obsługi wielu kont pamiętają ścieżkę /cloudflare.ini.
    if [[ -f "$CERTBOT_CLOUDFLARE_DIR/$CF_DEFAULT.ini" ]]; then
      cp -p "$CERTBOT_CLOUDFLARE_DIR/$CF_DEFAULT.ini" "$CERTBOT_CLOUDFLARE_INI" || return 1
      extra+=(-v "$CERTBOT_CLOUDFLARE_INI:/cloudflare.ini:ro")
    fi
  fi
  docker run --rm -v "$CERTBOT_DIR:/etc/letsencrypt" -v "$ACME_WEBROOT:/webroot" ${extra[@]+"${extra[@]}"} "$image" "$@" >&2
}

has_cert() { [[ -n "$HAPROXY_CERT_DIR" && -f "$HAPROXY_CERT_DIR/$1.pem" ]]; }

# Składa PEM dla HAProxy. Zwraca 0, gdy plik się zmienił, 1 gdy jest aktualny, 2 przy błędzie.
sync_cert() {
  local live="$CERTBOT_DIR/live/$1" target="$HAPROXY_CERT_DIR/$1.pem" new="$WORK_DIR/$1.pem"
  (umask 077; cat "$live/fullchain.pem" "$live/privkey.pem" >"$new") || return 2
  if cmp -s "$new" "$target"; then return 1; fi
  if [[ -f "$target" ]]; then cp -p "$target" "$WORK_DIR/$1.pem.old" || return 2; fi
  write_file "$target" 640 <"$new" || return 2
  chown "0:$HAPROXY_CERT_GID" "$target" || return 2
}

restore_cert() {
  if [[ -f "$WORK_DIR/$1.pem.old" ]]; then
    cp -p "$WORK_DIR/$1.pem.old" "$HAPROXY_CERT_DIR/$1.pem"
  else
    rm -f "$HAPROXY_CERT_DIR/$1.pem"
  fi
}

issue_cert() {
  local code=0 method=(--webroot -w /webroot)
  if has_cert "$FQDN"; then return 0; fi
  log "Wystawiam certyfikat dla $FQDN"
  if [[ -n "$CF_ACCOUNT" ]] && cloudflare "$CF_ACCOUNT" check "$FQDN"; then
    method=(--dns-cloudflare --dns-cloudflare-credentials "/cloudflare/$CF_ACCOUNT.ini" --dns-cloudflare-propagation-seconds 30)
  else
    # HAProxy musi zdążyć przeładować się i znaleźć kontener $ACME_CONTAINER.
    sleep 5
  fi
  certbot certonly "${method[@]}" -d "$FQDN" --cert-name "$FQDN" --email "$CERTBOT_EMAIL" \
    --agree-tos --no-eff-email --non-interactive --keep-until-expiring || return 1
  sync_cert "$FQDN" || code=$?
  if [[ $code -eq 2 ]]; then
    restore_cert "$FQDN"
    return 1
  fi
  if ! { { [[ "$PROXY" != "nginx" ]] || upstream_reload; } && proxy_apply; }; then
    restore_cert "$FQDN"
    return 1
  fi
}

# Usuwa tylko certyfikaty wystawione tym skryptem; własne pliki PEM zostają.
drop_cert() {
  [[ -n "$1" && -d "$CERTBOT_DIR/live/$1" ]] || return 0
  rm -f "$HAPROXY_CERT_DIR/$1.pem"
  certbot delete --cert-name "$1" --non-interactive || warn "Nie udało się usunąć certyfikatu $1 z certbota."
}

cmd_renew_certs() {
  local dir fqdn code failed=0 changed=()
  if [[ -z "$CERTBOT_EMAIL" || ! -d "$CERTBOT_DIR/live" ]]; then
    log "Brak certyfikatów do odnowienia."
    return 0
  fi
  certbot renew --non-interactive || failed=1
  for dir in "$CERTBOT_DIR"/live/*/; do
    [[ -d "$dir" ]] || continue
    fqdn="$(basename "$dir")"
    code=0
    sync_cert "$fqdn" || code=$?
    case $code in
      0) changed+=("$fqdn") ;;
      2) warn "Nie udało się złożyć pliku PEM dla $fqdn."; failed=1 ;;
    esac
  done
  if [[ ${#changed[@]} -gt 0 ]]; then
    if proxy_reload_certs; then
      log "Odnowiono: ${changed[*]}"
    else
      for fqdn in "${changed[@]}"; do restore_cert "$fqdn"; done
      die "Serwer WWW odrzucił nowe certyfikaty. Poprzednie zostały przywrócone."
    fi
  fi
  # O zbliżającym się końcu ważności ostrzeże --check, więc jedna nieudana próba nie alarmuje.
  [[ $failed -eq 0 ]] || die "Część certyfikatów nie została odnowiona. Szczegóły są w komunikatach certbota powyżej."
}

# ============================================================================
# REJESTR OBRAZÓW
# ============================================================================
credentials_file() { printf '%s/registry/.credentials' "$BASE_DIR"; }

# Hasło jest losowe i leży w /opt/registry/.credentials (600); kontener dostaje tylko skrót.
write_registry_auth() {
  local dir file line password
  dir="$(service_dir "$NAME")" file="$(credentials_file)"
  [[ ! -s "$file" || ! -s "$dir/auth/htpasswd" ]] || return 0
  password="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  line="$(printf '%s\n' "$password" | docker run -i --rm --entrypoint htpasswd "$HTPASSWD_IMAGE" -Bin docker | head -n 1)"
  [[ "$line" == docker:* ]] || die "Nie udało się przygotować hasła rejestru."
  printf 'USERNAME=docker\nPASSWORD=%s\n' "$password" | write_file "$file" 600
  printf '%s\n' "$line" | write_file "$dir/auth/htpasswd" 644
}

registry_login() {
  if meta_get "$(credentials_file)" PASSWORD | docker login "$FQDN" --username docker --password-stdin >/dev/null 2>&1; then
    log "Serwer jest zalogowany do rejestru $FQDN."
  else
    warn "Serwer nie zalogował się do rejestru. Sprawdź DNS i ponów: docker-service --registry $FQDN"
  fi
}

cmd_registry() {
  NAME="registry" REGISTRY=1 TLS=1
  valid_fqdn "$FQDN" || die "Nieprawidłowa domena: '$FQDN'"
  if [[ -f "$(meta_file "$NAME")" && ! -f "$(credentials_file)" ]]; then
    die "Usługa 'registry' już istnieje i nie jest rejestrem docker-service."
  fi
  IMAGE="$REGISTRY_IMAGE" MODE="subdomain" PORT=5000
  VOLUMES=("data:/var/lib/registry" "auth:/auth:ro")
  ENV_VARS=("REGISTRY_AUTH=htpasswd" "REGISTRY_AUTH_HTPASSWD_REALM=registry"
    "REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd" "REGISTRY_STORAGE_DELETE_ENABLED=true")
  cmd_deploy
}

cmd_registry_gc() {
  local code=0
  NAME="registry"
  require_service "$NAME"
  [[ -f "$(credentials_file)" ]] || die "Usługa 'registry' nie jest rejestrem docker-service."
  # Wysyłanie obrazu w trakcie czyszczenia mogłoby go uszkodzić, więc rejestr na chwilę staje.
  compose "$NAME" stop >&2
  compose "$NAME" run --rm "$NAME" garbage-collect /etc/distribution/config.yml >&2 || code=$?
  compose "$NAME" up -d >&2
  [[ $code -eq 0 ]] || die "Czyszczenie rejestru nie powiodło się. Rejestr znów działa."
  log "Zwolniono miejsce po usuniętych obrazach."
}

# ============================================================================
# ALIASY
# ============================================================================
alias_user() { printf '%s' "${ALIAS_USER:-root}"; }

alias_user_home() {
  getent passwd "$(alias_user)" | cut -d: -f6
}

alias_file_user() { printf '%s/.bashrc.d/docker-aliases' "$(alias_user_home)"; }

alias_file() {
  if [[ "$ALIAS_SCOPE" == "user" ]]; then alias_file_user; else printf '%s' "$ALIAS_FILE_SYSTEM"; fi
}

# strip_block PLIK NAZWA -> treść bez bloku usługi
strip_block() {
  awk -v b="# BEGIN $2" -v e="# END $2" '$0 == b { skip = 1 } !skip { print } $0 == e { skip = 0 }' "$1"
}

alias_taken() {
  local candidate=$1 file home
  if { compgen -b; compgen -k; } | grep -Fx -- "$candidate" >/dev/null; then return 0; fi
  if type -P -- "$candidate" >/dev/null; then return 0; fi
  home="$(alias_user_home)"
  for file in "$(alias_file)" "$home/.bashrc" "$home/.bash_aliases"; do
    [[ -f "$file" ]] || continue
    if strip_block "$file" "$NAME" | grep -E "^[[:space:]]*alias[[:space:]]+$candidate=" >/dev/null; then return 0; fi
  done
  return 1
}

resolve_alias_name() {
  local wanted="${ALIAS_NAME:-$NAME}"
  if [[ $NO_ALIAS -eq 1 ]]; then ALIAS_NAME=""; return 0; fi
  if alias_taken "$wanted"; then
    warn "Alias '$wanted' koliduje z istniejącym poleceniem. Używam '$NAME-sh'."
    wanted="$NAME-sh"
    ! alias_taken "$wanted" || die "Alias '$wanted' też jest zajęty. Podaj inny przez --alias albo użyj --no-alias."
  fi
  ALIAS_NAME="$wanted"
}

detect_shell() {
  case "$SHELL_KIND" in
    bash|sh) printf '/bin/%s' "$SHELL_KIND" ;;
    *) if docker exec "$NAME" /bin/bash -c true >/dev/null 2>&1; then printf '/bin/bash'; else printf '/bin/sh'; fi ;;
  esac
}

ensure_user_alias_loaded() {
  local home rc user group
  user="$(alias_user)" home="$(alias_user_home)"
  group="$(id -gn "$user")"
  rc="$home/.bashrc"
  if ! grep -Fq '.bashrc.d/docker-aliases' "$rc" 2>/dev/null; then
    # shellcheck disable=SC2016
    printf '\n[ -r "$HOME/.bashrc.d/docker-aliases" ] && . "$HOME/.bashrc.d/docker-aliases"\n' >>"$rc"
  fi
  chown "$user:$group" "$rc" "$home/.bashrc.d" "$home/.bashrc.d/docker-aliases"
}

alias_remove_from() {
  local file=$1
  [[ -f "$file" ]] || return 0
  grep -Fxq "# BEGIN $NAME" "$file" || return 0
  strip_block "$file" "$NAME" >"$WORK_DIR/aliases"
  cat "$WORK_DIR/aliases" >"$file"
}

alias_write() {
  local file shell_path
  alias_remove_from "$ALIAS_FILE_SYSTEM"
  alias_remove_from "$(alias_file_user)"
  [[ -n "$ALIAS_NAME" ]] || return 0
  file="$(alias_file)"
  shell_path="$(detect_shell)"
  mkdir -p "$(dirname "$file")"
  cat >>"$file" <<EOF
# BEGIN $NAME
# Gdy obraz nie ma tej powłoki, zmień ją: docker-service --name $NAME --shell bash|sh
alias $ALIAS_NAME='docker exec -it $NAME $shell_path'
# END $NAME
EOF
  chmod 644 "$file"
  if [[ "$ALIAS_SCOPE" == "user" ]]; then ensure_user_alias_loaded; fi
  log "Alias '$ALIAS_NAME' -> $shell_path w $file (działa po ponownym zalogowaniu)."
}

# ============================================================================
# POLECENIA
# ============================================================================
cmd_deploy() {
  local healthy=1 cert_ok=1 dns_ok=1 uses_proxy=0 old_image_id=""
  need NAME --name "Nazwa usługi" "" valid_name
  require_name "$NAME"
  load_existing
  change_volumes
  collect_params
  validate_params
  # Wpis w proxy dotyczy tylko usług, które go potrzebują albo miały wcześniej.
  if needs_proxy "$MODE" || needs_proxy "$PREV_MODE"; then
    uses_proxy=1
    proxy_preflight
  fi
  check_cloudflare_token
  resolve_cf_account
  check_conflicts
  resolve_alias_name
  allocate_local_port
  detect_volumes

  if [[ -n "$PREV_IMAGE" && "$PREV_IMAGE" != "$IMAGE" ]]; then
    old_image_id="$(container_image_id)"
    if [[ -n "$old_image_id" ]]; then PREVIOUS_IMAGE="$PREV_IMAGE"; fi
  fi
  backup_service_files
  ROLLBACK_ARMED=1
  create_directories
  if [[ $REGISTRY -eq 1 ]]; then write_registry_auth; fi
  write_env
  render_compose | write_file "$(compose_file "$NAME")" 644
  write_meta
  if uses_shared_network; then ensure_network; fi
  ensure_service_network
  write_cloudflare_ips
  compose "$NAME" config -q
  log "Uruchamiam kontener '$NAME' ($IMAGE)"
  compose "$NAME" up -d --remove-orphans >&2
  if [[ $uses_proxy -eq 1 ]]; then proxy_apply || die "Nie udało się skonfigurować $PROXY."; fi
  ROLLBACK_ARMED=0
  if [[ -n "$old_image_id" ]]; then docker tag "$old_image_id" "$(rollback_tag)" || warn "Nie zachowano poprzedniej wersji obrazu."; fi
  rm -f "$(service_dir "$NAME")/.service.removed"
  if [[ "$PREV_GROUP" != "$GROUP" ]]; then release_group "$PREV_GROUP"; fi
  if [[ "$PREV_FQDN" != "$FQDN" ]]; then drop_cert "$PREV_FQDN"; fi
  if [[ "$PREV_CLOUDFLARE" == "1" ]] && [[ "$PREV_FQDN" != "$FQDN" || "$CLOUDFLARE" != "1" || ( -n "$PREV_CF_ACCOUNT" && "$PREV_CF_ACCOUNT" != "$CF_ACCOUNT" ) ]]; then
    cloudflare_release "$PREV_FQDN" "$PREV_CF_ACCOUNT"
  fi
  if [[ "$CLOUDFLARE" == "1" ]] && cloudflare_token_set && ! cloudflare_ensure "$FQDN" "$CF_ACCOUNT"; then
    dns_ok=0
    warn "Nie ustawiono wpisów Cloudflare dla $FQDN. Popraw przyczynę i ponów: docker-service --name $NAME"
  fi
  if [[ "$TLS" == "1" ]] && ! issue_cert; then
    cert_ok=0
    warn "Nie udało się wystawić certyfikatu dla $FQDN. Usługa działa po HTTP. Sprawdź DNS i port 80, potem ponów: docker-service --name $NAME"
  fi

  check_running "$NAME" || healthy=0
  if [[ $REGISTRY -eq 1 ]] && has_cert "$FQDN"; then registry_login; fi
  alias_write || warn "Nie udało się zapisać aliasu."
  if [[ "$MODE" == "port" && "$EXT_PORT" != "$PREV_EXT_PORT" ]]; then
    log "Zapora nie zmienia się sama. Jeśli jej używasz, wpuść port $EXT_PORT: docker-service-firewall --allow $EXT_PORT (z pełną listą portów)."
  fi
  print_summary
  [[ $healthy -eq 1 ]] || exit "$EXIT_NOT_RUNNING"
  [[ $cert_ok -eq 1 ]] || exit "$EXIT_NO_CERT"
  [[ $dns_ok -eq 1 ]] || exit "$EXIT_NO_DNS"
}

print_summary() {
  local address
  if [[ "$MODE" == "port" ]]; then
    address="port $EXT_PORT ($PROTO)"
  elif [[ "$MODE" == "internal" ]]; then
    address="tylko wewnątrz sieci"
  elif [[ "$CLOUDFLARE" == "1" ]] || has_cert "$FQDN" || [[ -n "$HAPROXY_TLS_CERT" && -z "$HAPROXY_CERT_DIR" ]]; then
    address="https://$FQDN"
  else
    address="http://$FQDN"
  fi
  log "Gotowe: $NAME | $address | sieć: $(service_network) | pliki: $(service_dir "$NAME")"
}

confirm_remove() {
  local answer what="usługę '$NAME' i BEZPOWROTNIE katalog $(service_dir "$NAME") z danymi"
  [[ $KEEP_DATA -eq 0 ]] || what="usługę '$NAME' (dane zostają)"
  [[ $ASSUME_YES -eq 0 ]] || return 0
  is_interactive || die "Usunięcie bez terminala wymaga opcji --yes."
  read -r -p "Usunąć $what? Wpisz nazwę usługi, aby potwierdzić: " answer || die "Przerwano."
  [[ "$answer" == "$NAME" ]] || die "Anulowano."
}

cmd_remove() {
  local dir group fqdn proxied line cf_account
  require_service "$NAME"
  confirm_remove
  MODE="$(meta_get "$(meta_file "$NAME")" MODE)"
  if needs_proxy "$MODE"; then proxy_preflight; fi
  dir="$(service_dir "$NAME")"
  group="$(meta_get "$(meta_file "$NAME")" GROUP)"
  fqdn="$(meta_get "$(meta_file "$NAME")" FQDN)"
  proxied="$(meta_get "$(meta_file "$NAME")" CLOUDFLARE)"
  cf_account="$(meta_get "$(meta_file "$NAME")" CF_ACCOUNT)"
  load_alias_owner "$(meta_file "$NAME")"

  EXCLUDE_NAME="$NAME"
  if needs_proxy "$MODE"; then
    proxy_apply || die "Nie udało się usunąć wpisu z $PROXY. Usługa pozostała bez zmian."
  fi
  if [[ -f "$dir/compose.yaml" ]]; then
    compose "$NAME" down --remove-orphans >&2
  fi
  alias_remove_from "$ALIAS_FILE_SYSTEM"
  alias_remove_from "$(alias_file_user)"
  while IFS= read -r line; do
    if [[ "$line" == LINK=* ]]; then remove_link "$NAME" "${line#LINK=}"; fi
  done <"$(meta_file "$NAME")"
  release_group "$group"
  drop_cert "$fqdn"
  docker image rm "$(rollback_tag)" >/dev/null 2>&1 || true
  if [[ "$proxied" == "1" ]]; then cloudflare_release "$fqdn" "$cf_account"; fi
  if [[ "$NAME" == "registry" && -f "$dir/.credentials" ]]; then docker logout "$fqdn" >/dev/null 2>&1 || true; fi

  if [[ $KEEP_DATA -eq 1 ]]; then
    : >"$dir/.service.removed"
    rm -f "$dir/compose.yaml" "$dir/$META_NAME"
    log "Usunięto '$NAME'. Dane zostały w $dir"
  else
    rm -rf "${BASE_DIR:?}/${NAME:?}"
    if [[ -d "$SERVICE_BACKUP_DIR/$NAME" ]]; then log "Kopie zapasowe zostały w $SERVICE_BACKUP_DIR/$NAME"; fi
    log "Usunięto '$NAME' razem z danymi. Sieć $DOCKER_NETWORK i obraz zostały."
  fi
}

# ============================================================================
# ISTNIEJĄCE ZESTAWY
# ============================================================================
stack_file() { printf '%s/%s.conf' "$STACKS_DIR" "$1"; }
is_stack() { [[ -f "$(stack_file "$1")" ]]; }

# Wiersze: rodzaj (project|container), nazwa, liczba kontenerów. Bez usług dks i jego własnych kontenerów.
discover_rows() {
  local project name
  docker ps -a --format '{{.Label "com.docker.compose.project"}}|{{.Names}}' | while IFS='|' read -r project name; do
    if [[ -n "$project" ]]; then printf 'project\t%s\n' "$project"; else printf 'container\t%s\n' "$name"; fi
  done | sort | uniq -c | while read -r count kind name; do
    valid_name "$name" || continue
    [[ ! -f "$(meta_file "$name")" && "$name" != "$PANEL_TUNNEL_NAME" ]] || continue
    [[ "$name" != "haproxy" || "$HAPROXY_RUNTIME" != "container" ]] || continue
    printf '%s\t%s\t%s\n' "$kind" "$name" "$count"
  done
}

cmd_discover() {
  local kind name count
  if [[ $PORCELAIN -eq 1 ]]; then discover_rows; return 0; fi
  printf '%-24s %-12s %-12s %s\n' NAZWA RODZAJ KONTENERY "W PANELU"
  discover_rows | while IFS=$'\t' read -r kind name count; do
    printf '%-24s %-12s %-12s %s\n' "$name" "$([[ "$kind" == project ]] && echo zestaw || echo kontener)" "$count" "$(is_stack "$name" && echo tak || echo nie)"
  done
}

cmd_adopt() {
  local kind
  require_name "$NAME"
  [[ ! -f "$(meta_file "$NAME")" ]] || die "'$NAME' jest już usługą dks."
  [[ -z "$STACK_URL" || "$STACK_URL" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/%-]*)?$ ]] || die "Nieprawidłowy adres: '$STACK_URL' (np. https://poczta.example.com)"
  kind="$(discover_rows | awk -F '\t' -v n="$NAME" '$2 == n { k = $1 } END { print k }')"
  [[ -n "$kind" ]] || die "Na serwerze nie ma zestawu ani kontenera '$NAME'. Lista: docker-service --discover"
  if [[ -z "$STACK_URL" ]] && is_stack "$NAME"; then STACK_URL="$(meta_get "$(stack_file "$NAME")" URL)"; fi
  mkdir -p "$STACKS_DIR"
  printf 'NAME=%s\nKIND=%s\nURL=%s\n' "$NAME" "$kind" "$STACK_URL" | write_file "$(stack_file "$NAME")" 644
  # Zestaw zatrzymany przed dodaniem nie jest awarią.
  if [[ "$(stack_running "$NAME")" -eq 0 ]]; then : >"$STACKS_DIR/$NAME.stopped"; fi
  log "'$NAME' jest w panelu. Zestaw działa tak jak dotąd."
}

cmd_unadopt() {
  is_stack "$NAME" || die "'$NAME' nie jest dodanym zestawem."
  rm -f "$(stack_file "$NAME")" "$STACKS_DIR/$NAME.stopped"
  log "'$NAME' zniknął z panelu. Zestaw działa dalej."
}

stack_containers() {
  if [[ "$(meta_get "$(stack_file "$1")" KIND)" == "project" ]]; then
    docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.Names}}'
  else
    printf '%s\n' "$1"
  fi
}

stack_running() {
  local container count=0
  while IFS= read -r container; do
    if [[ "$(docker container inspect -f '{{.State.Status}}' "$container" 2>/dev/null)" == "running" ]]; then count=$((count + 1)); fi
  done < <(stack_containers "$1")
  printf '%s' "$count"
}

# Używa istniejących kontenerów: start i stop niczego nie odtwarzają ani nie aktualizują.
stack_lifecycle() {
  if [[ "$(meta_get "$(stack_file "$NAME")" KIND)" == "project" ]]; then
    docker compose -p "$NAME" "$ACTION" >&2 || die "Docker nie wykonał polecenia '$ACTION' dla zestawu '$NAME'."
  else
    docker "$ACTION" "$NAME" >&2 || die "Docker nie wykonał polecenia '$ACTION' dla '$NAME'."
  fi
  if [[ "$ACTION" == "stop" ]]; then
    : >"$STACKS_DIR/$NAME.stopped"
    log "Zatrzymano zestaw '$NAME'."
    return 0
  fi
  rm -f "$STACKS_DIR/$NAME.stopped"
  sleep 5
  if [[ -n "$(stack_problems "$NAME")" ]]; then
    stack_problems "$NAME" | cut -f2 | while IFS= read -r line; do warn "$line"; done
    exit "$EXIT_NOT_RUNNING"
  fi
  log "Zestaw '$NAME' działa."
}

# Wiersze jak w find_problems, po jednym na kontener zestawu
stack_problems() {
  local container state restarts oom health policy previous
  while IFS= read -r container; do
    IFS='|' read -r state restarts oom health policy < <(docker container inspect \
      -f '{{.State.Status}}|{{.RestartCount}}|{{.State.OOMKilled}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.HostConfig.RestartPolicy.Name}}' \
      "$container" 2>/dev/null || echo 'brak kontenera|0|false||') || true
    # Kontener bez polityki restartu to zwykle jednorazowe zadanie, np. migracja bazy.
    if [[ "$state" == "exited" && ( "$policy" == "no" || -z "$policy" ) ]]; then continue; fi
    previous="$(restart_count "$container")"
    if [[ "$state" != "running" ]]; then
      printf 'stack-down:%s\tZestaw %s: kontener %s nie działa (stan: %s%s).\n' "$container" "$1" "$container" "$state" \
        "$([[ "$oom" != "true" ]] || printf ', zabrakło mu pamięci')"
    elif [[ "$health" == "unhealthy" ]]; then
      printf 'stack-health:%s\tZestaw %s: test stanu kontenera %s zgłasza błąd.\n' "$container" "$1" "$container"
    elif [[ "${restarts:-0}" -gt "${previous:-0}" ]]; then
      printf 'stack-restarts:%s\tZestaw %s: kontener %s sam się restartuje (%s razy).\n' "$container" "$1" "$container" "$restarts"
    fi
  done < <(stack_containers "$1")
}

cmd_lifecycle() {
  local line
  if [[ ! -f "$(meta_file "$NAME")" ]] && is_stack "$NAME"; then stack_lifecycle; return 0; fi
  require_service "$NAME"
  case "$ACTION" in
    start)
      GROUP="$(meta_get "$(meta_file "$NAME")" GROUP)"
      NETWORK="$(meta_get "$(meta_file "$NAME")" NETWORK)"
      while IFS= read -r line; do
        if [[ "$line" == LINK=* ]]; then LINKS+=("${line#LINK=}"); fi
      done <"$(meta_file "$NAME")"
      MODE="$(meta_get "$(meta_file "$NAME")" MODE)"
      if uses_shared_network; then ensure_network; fi
      if [[ -n "$GROUP$NETWORK" ]]; then ensure_service_network; fi
      compose "$NAME" up -d >&2 ;;
    restart) compose "$NAME" restart >&2 ;;
    stop)    compose "$NAME" stop >&2; : >"$(service_dir "$NAME")/$STOPPED_NAME"; log "Zatrzymano '$NAME'."; return 0 ;;
  esac
  check_running "$NAME" || exit "$EXIT_NOT_RUNNING"
  log "Usługa '$NAME' działa."
}

cmd_apply_env() {
  local target
  require_service "$NAME"
  target="$(service_dir "$NAME")/.env"
  (umask 077; tr -d '\r' >"$WORK_DIR/env.new")
  (umask 077; if [[ -f "$target" ]]; then cat "$target"; fi >"$WORK_DIR/env.old")

  write_file "$target" 600 <"$WORK_DIR/env.new"
  if ! compose "$NAME" config -q >&2; then
    write_file "$target" 600 <"$WORK_DIR/env.old"
    die "Compose odrzucił nowe zmienne. Poprzedni plik .env został przywrócony."
  fi
  if ! compose "$NAME" up -d >&2; then
    write_file "$target" 600 <"$WORK_DIR/env.old"
    compose "$NAME" up -d >&2 || true
    die "Nie udało się uruchomić kontenera. Poprzedni plik .env został przywrócony."
  fi
  write_file "$target.bak" 600 <"$WORK_DIR/env.old"
  check_running "$NAME" || exit "$EXIT_NOT_RUNNING"
  log "Zapisano zmienne i odtworzono kontener '$NAME'. Poprzednia wersja: $target.bak"
}

cmd_list() {
  local meta name route state
  printf '%-24s %-10s %-34s %s\n' NAZWA STAN ADRES OBRAZ
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)"
    route="$(meta_get "$meta" FQDN)"
    if [[ "$(meta_get "$meta" MODE)" == "internal" ]]; then route="wewnetrzna"; fi
    [[ -n "$route" ]] || route="port $(meta_get "$meta" EXT_PORT)"
    state="$(docker container inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo brak)"
    printf '%-24s %-10s %-34s %s\n' "$name" "$state" "$route" "$(meta_get "$meta" IMAGE)"
  done
  for meta in "$STACKS_DIR"/*.conf; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)" route="$(meta_get "$meta" URL)"
    printf '%-24s %-10s %-34s %s\n' "$name" "$([[ "$(stack_running "$name")" -gt 0 ]] && echo running || echo exited)" "${route:--}" "(zestaw)"
  done
}

# Wiersze: port, rodzaj (proxy|service|local|system), właściciel, cel; rozdzielone tabulatorem.
port_rows() {
  local meta name target
  if [[ "$PROXY" == "haproxy" ]]; then printf '%s\tproxy\tHAProxy\tHTTP\n' "$HTTP_PORT"; fi
  if [[ -n "$HAPROXY_TLS_CERT" ]]; then printf '%s\tproxy\tHAProxy\tHTTPS\n' "$HTTPS_PORT"; fi
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)"
    target="$name:$(meta_get "$meta" PORT)"
    if [[ "$(meta_get "$meta" MODE)" == "port" ]]; then
      printf '%s\tservice\t%s\t%s\n' "$(meta_get "$meta" EXT_PORT)" "$name" "$target"
    fi
    if [[ -n "$(meta_get "$meta" LOCAL_PORT)" ]]; then
      printf '%s\tlocal\t%s\t%s\n' "$(meta_get "$meta" LOCAL_PORT)" "$name" "$target"
    fi
  done
  command -v ss >/dev/null 2>&1 || return 0
  ss -Hltnp 2>/dev/null | awk '{
    port = $4; sub(/.*:/, "", port)
    addr = $4; sub(/:[0-9]+$/, "", addr)
    proc = $6; if (!sub(/^users:\(\("/, "", proc)) proc = "?"; sub(/".*/, "", proc)
    printf "%s\tsystem\t%s\t%s\n", port, proc, addr
  }'
}

cmd_ports() {
  local port kind owner target rows
  # Pierwszy wpis dla portu wygrywa, więc nasłuch HAProxy nie dubluje wpisu usługi.
  rows="$(port_rows | awk -F '\t' '!seen[$1]++' | sort -n)"
  if [[ $PORCELAIN -eq 1 ]]; then printf '%s\n' "$rows"; return 0; fi
  printf '%-7s %-10s %-24s %s\n' PORT RODZAJ KTO CEL
  while IFS=$'\t' read -r port kind owner target; do
    case "$kind" in
      proxy) kind="wspolny" ;; service) kind="usluga" ;; local) kind="lokalny" ;; *) kind="system" ;;
    esac
    printf '%-7s %-10s %-24s %s\n' "$port" "$kind" "$owner" "$target"
  done <<<"$rows"
}

# ============================================================================
# KOPIE ZAPASOWE
# ============================================================================
# backup_service USŁUGA: ścieżka gotowej kopii trafia do BACKUP_FILE.
# Działa też w pętli po usługach, dlatego błędy zwraca zamiast przerywać skrypt.
backup_service() {
  local name=$1 target="$SERVICE_BACKUP_DIR/$1" id part code=0
  mkdir -p "$target" && chmod 700 "$SERVICE_BACKUP_DIR" "$target" || return 1
  id="$(date +%Y%m%d-%H%M%S)"
  while [[ -e "$target/$id.tar.gz" ]]; do sleep 1; id="$(date +%Y%m%d-%H%M%S)"; done
  part="$target/.$id.part"
  if [[ $LIVE -eq 0 && "$(docker container inspect -f '{{.State.Status}}' "$name" 2>/dev/null)" == "running" ]]; then
    log "Zatrzymuję '$name' na czas kopii"
    BACKUP_STOPPED="$name"
    compose "$name" stop >&2 || return 1
  fi
  (umask 077; tar -C "$BASE_DIR" --numeric-owner -czf "$part" "$name") >&2 || code=$?
  if [[ -n "$BACKUP_STOPPED" ]]; then
    BACKUP_STOPPED=""
    compose "$name" start >&2 || { err "Nie udało się ponownie uruchomić '$name'."; rm -f "$part"; return 1; }
  fi
  if [[ $code -eq 1 && $LIVE -eq 1 ]] && gzip -t "$part"; then
    warn "Część plików zmieniła się w trakcie kopii '$name'. Pewniejsza jest kopia bez --live."
    code=0
  fi
  if [[ $code -ne 0 ]] || ! gzip -t "$part"; then
    err "Kopia '$name' nie powiodła się (sprawdź wolne miejsce w $SERVICE_BACKUP_DIR)."
    rm -f "$part"
    return 1
  fi
  BACKUP_FILE="$target/$id.tar.gz"
  mv "$part" "$BACKUP_FILE" || return 1
  log "Kopia: $BACKUP_FILE ($(du -h "$BACKUP_FILE" | cut -f1 | tr -d ' '))"
  prune_service_backups "$target"
}

prune_service_backups() {
  local old
  while IFS= read -r old; do
    # Nie usuwamy kopii, z której właśnie przywracamy.
    if [[ "$old" != "$RESTORE_ID.tar.gz" ]]; then rm -f "$1/$old"; fi
  done < <(cd "$1" && ls -1 | sort -r | tail -n "+$((SERVICE_BACKUP_KEEP + 1))")
}

send_backup() {
  [[ -n "$SERVICE_BACKUP_REMOTE" ]] || return 0
  command -v rsync >/dev/null 2>&1 || { err "SERVICE_BACKUP_REMOTE wymaga programu rsync."; return 1; }
  # -R zachowuje katalog usługi po drugiej stronie.
  (cd "$SERVICE_BACKUP_DIR" && rsync -aR -e 'ssh -o BatchMode=yes' "./${1#"$SERVICE_BACKUP_DIR"/}" "$SERVICE_BACKUP_REMOTE/") >&2 || return 1
  log "Kopia wysłana do $SERVICE_BACKUP_REMOTE"
}

cmd_backup() {
  require_service "$NAME"
  backup_service "$NAME" || exit 1
  if ! send_backup "$BACKUP_FILE"; then
    warn "Kopia jest na serwerze, ale nie udało się jej wysłać do $SERVICE_BACKUP_REMOTE."
    exit "$EXIT_NO_REMOTE"
  fi
}

cmd_backup_all() {
  local meta name failed="" unsent=0
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)"
    if ! backup_service "$name"; then failed+=" $name"; continue; fi
    send_backup "$BACKUP_FILE" || unsent=1
  done
  if [[ -n "$failed" ]]; then
    notify problem "Nie udało się zrobić kopii zapasowej:$failed" || true
    die "Bez kopii zostały:$failed"
  fi
  if [[ $unsent -eq 1 ]]; then
    notify problem "Kopie zapasowe nie trafiły na drugi serwer." || true
    warn "Nie wszystkie kopie udało się wysłać do $SERVICE_BACKUP_REMOTE."
    exit "$EXIT_NO_REMOTE"
  fi
}

cmd_backups() {
  local file name
  for file in "$SERVICE_BACKUP_DIR"/*/*.tar.gz; do
    [[ -f "$file" ]] || continue
    name="$(basename "$(dirname "$file")")"
    [[ -z "$NAME" || "$name" == "$NAME" ]] || continue
    printf '%-24s %-18s %s\n' "$name" "$(basename "$file" .tar.gz)" "$(du -h "$file" | cut -f1 | tr -d ' ')"
  done
}

confirm_restore() {
  local answer
  [[ $ASSUME_YES -eq 0 ]] || return 0
  is_interactive || die "Przywracanie bez terminala wymaga opcji --yes."
  read -r -p "Zastąpić obecne dane usługi '$NAME' kopią $RESTORE_ID? Wpisz nazwę usługi, aby potwierdzić: " answer || die "Przerwano."
  [[ "$answer" == "$NAME" ]] || die "Anulowano."
}

cmd_restore() {
  local file stage
  require_name "$NAME"
  [[ "$RESTORE_ID" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "Podaj kopię: --from ID (lista: docker-service --backups)."
  file="$SERVICE_BACKUP_DIR/$NAME/$RESTORE_ID.tar.gz"
  [[ -f "$file" ]] || die "Nie ma kopii $RESTORE_ID usługi '$NAME'."
  # Rozpakowanie obok, na tym samym dysku: podmiana to potem tylko zmiana nazw.
  stage="$(mktemp -d "$BASE_DIR/.restore.XXXXXX")"
  STAGE_DIR="$stage"
  tar -C "$stage" --numeric-owner -xpzf "$file" || die "Nie udało się rozpakować kopii."
  [[ -f "$stage/$NAME/$META_NAME" ]] || die "Kopia nie zawiera usługi '$NAME'."

  if [[ -f "$(meta_file "$NAME")" ]]; then
    confirm_restore
    restore_data "$stage"
  else
    restore_removed "$stage"
  fi
}

# Istniejąca usługa: wracają dane i zmienne, a domena, porty i sieci zostają obecne.
restore_data() {
  local stage=$1 dir entry base moved=()
  dir="$(service_dir "$NAME")"
  log "Najpierw kopia obecnego stanu, żeby można było się z tego wycofać."
  LIVE=0
  backup_service "$NAME" || die "Bez kopii obecnego stanu nie przywracam danych."
  compose "$NAME" stop >&2
  mkdir "$stage/old"
  for entry in "$stage/$NAME"/* "$stage/$NAME"/.[!.]*; do
    [[ -e "$entry" ]] || continue
    base="$(basename "$entry")"
    case "$base" in "$META_NAME"|compose.yaml|.env.bak|.service.removed|"$STOPPED_NAME") continue ;; esac
    if [[ -e "$dir/$base" ]]; then mv "$dir/$base" "$stage/old/$base"; fi
    moved+=("$base")
    mv "$entry" "$dir/$base"
  done
  if ! compose "$NAME" up -d >&2; then
    for base in ${moved[@]+"${moved[@]}"}; do
      rm -rf "${dir:?}/$base"
      if [[ -e "$stage/old/$base" ]]; then mv "$stage/old/$base" "$dir/$base"; fi
    done
    compose "$NAME" up -d >&2 || true
    die "Usługa nie wstała z danymi z kopii. Poprzednie dane zostały przywrócone."
  fi
  log "Przywrócono dane '$NAME' z kopii $RESTORE_ID. Poprzedni stan: $(basename "$BACKUP_FILE" .tar.gz)"
  check_running "$NAME" || exit "$EXIT_NOT_RUNNING"
}

# Usunięta usługa: odtwarzamy katalog i wdrażamy ją od nowa z zapisanych ustawień.
restore_removed() {
  local dir meta
  ensure_dir_is_ours
  dir="$(service_dir "$NAME")"
  [[ ! -e "$dir" ]] || die "W $dir są dane zachowane po usunięciu usługi. Przenieś je w inne miejsce i spróbuj ponownie."
  mv "$1/$NAME" "$dir"
  RESTORED_NEW=1 ROLLBACK_ARMED=1
  meta="$(meta_file "$NAME")"
  # Powiązane usługi i dawny port lokalny mogły zniknąć, a poprzedni obraz usunęliśmy razem z usługą.
  grep -Ev '^(LINK|LOCAL_PORT|PINNED|PREVIOUS_IMAGE)=' "$meta" >"$WORK_DIR/meta"
  cat "$WORK_DIR/meta" >"$meta"
  cmd_deploy
}

# ============================================================================
# AKTUALIZACJE OBRAZÓW
# ============================================================================
# Wraca do obrazu z rollback_tag. Tag zostaje, więc nie zależy od rejestru.
pin_previous() {
  PINNED=1
  write_service_files && compose "$NAME" up -d >&2
}

cmd_update() {
  local old_id new_id old_image
  require_service "$NAME"
  load_for_rewrite
  valid_image "$IMAGE" || die "Nieprawidłowa nazwa obrazu: '$IMAGE'"
  old_id="$(container_image_id)"
  [[ -n "$old_id" ]] || die "Usługa '$NAME' nie ma kontenera. Uruchom ją najpierw: docker-service --start $NAME"
  log "Pobieram $IMAGE"
  docker pull "$IMAGE" >&2 || die "Nie udało się pobrać obrazu $IMAGE. Nic nie zmieniono."
  new_id="$(docker image inspect -f '{{.Id}}' "$IMAGE")"
  if [[ "$old_id" == "$new_id" && "$PREV_IMAGE" == "$IMAGE" ]]; then
    log "Usługa '$NAME' ma już najnowszą wersję obrazu $IMAGE."
    return 0
  fi
  if [[ $BACKUP_FIRST -eq 1 ]]; then
    backup_service "$NAME" || die "Kopia się nie udała, więc nie aktualizuję."
  fi
  old_image="$PREV_IMAGE"
  # Po powrocie do poprzedniej wersji tag już na nią wskazuje.
  if [[ "$(meta_get "$(meta_file "$NAME")" PINNED)" != "1" ]]; then
    docker tag "$old_id" "$(rollback_tag)" || die "Nie udało się zachować poprzedniej wersji."
    PREVIOUS_IMAGE="$old_image"
  fi
  PINNED=""
  if ! { write_service_files && compose "$NAME" up -d >&2 && check_running "$NAME"; }; then
    warn "Nowa wersja nie działa. Wracam do poprzedniej."
    pin_previous || die "Nie udało się wrócić do poprzedniej wersji. Sprawdź: docker logs $NAME"
    die "Aktualizacja '$NAME' cofnięta. Działa poprzednia wersja, a dane mogły zostać już zmienione przez nową."
  fi
  log "Zaktualizowano '$NAME' do $IMAGE. Powrót: docker-service --rollback $NAME"
}

cmd_rollback() {
  require_service "$NAME"
  load_for_rewrite
  [[ "$PINNED" != "1" ]] || die "Usługa '$NAME' działa już na poprzedniej wersji."
  if [[ -z "$PREVIOUS_IMAGE" ]] || ! docker image inspect "$(rollback_tag)" >/dev/null 2>&1; then
    die "Usługa '$NAME' nie ma zapisanej poprzedniej wersji."
  fi
  backup_service_files
  ROLLBACK_ARMED=1
  pin_previous || die "Nie udało się uruchomić poprzedniej wersji."
  ROLLBACK_ARMED=0
  log "Usługa '$NAME' działa na poprzedniej wersji ($PREVIOUS_IMAGE). Dane się nie zmieniły."
  check_running "$NAME" || exit "$EXIT_NOT_RUNNING"
}

# ============================================================================
# POWIADOMIENIA
# ============================================================================
# notify problem|ok TREŚĆ. Bez skonfigurowanego kanału nic nie robi.
notify() {
  [[ -s "$NOTIFY_FILE" ]] || return 0
  python3 -I "$NOTIFY_HELPER" send "$1" <<<"$2" >&2 || { warn "Powiadomienie nie zostało wysłane."; return 1; }
}

# Wiersze: klucz, opis problemu; rozdzielone tabulatorem.
find_problems() {
  local meta name state restarts oom health previous pem use
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)"
    [[ ! -e "$BASE_DIR/$name/$STOPPED_NAME" ]] || continue
    IFS='|' read -r state restarts oom health < <(docker container inspect \
      -f '{{.State.Status}}|{{.RestartCount}}|{{.State.OOMKilled}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' \
      "$name" 2>/dev/null || echo 'brak kontenera|0|false|') || true
    previous="$(restart_count "$name")"
    if [[ "$state" != "running" ]]; then
      printf 'down:%s\tUsługa %s nie działa (stan: %s%s).\n' "$name" "$name" "$state" \
        "$([[ "$oom" != "true" ]] || printf ', zabrakło jej pamięci')"
    elif [[ "$health" == "unhealthy" ]]; then
      printf 'health:%s\tUsługa %s działa, ale jej test stanu zgłasza błąd.\n' "$name" "$name"
    elif [[ "${restarts:-0}" -gt "${previous:-0}" ]]; then
      printf 'restarts:%s\tUsługa %s sama się restartuje (%s razy od wdrożenia).\n' "$name" "$name" "$restarts"
    fi
  done

  for meta in "$STACKS_DIR"/*.conf; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)"
    if [[ ! -e "$STACKS_DIR/$name.stopped" ]]; then stack_problems "$name"; fi
  done

  if [[ "$PROXY" == "nginx" ]]; then
    state=running
    if ! tls_in_nginx; then
      systemctl is-active --quiet "$HAPROXY_UNIT" || state=zatrzymany
      # Aktualizacja BigBlueButton potrafi nadpisać haproxy.cfg.
      if compgen -G "$HAPROXY_CERT_DIR/*.pem" >/dev/null && ! upstream_certs_linked; then
        printf 'upstream-certs\tHAProxy przestał czytać certyfikaty dks, więc strony pokazują ostrzeżenie. Napraw: docker-service --setup-haproxy-certs\n'
      fi
    fi
    systemctl is-active --quiet "$NGINX_UNIT" || printf 'nginx\tnginx nie działa, więc żadna strona nie jest dostępna.\n'
  elif [[ "$HAPROXY_RUNTIME" == "container" ]]; then
    state="$(docker container inspect -f '{{.State.Status}}' "$HAPROXY_CONTAINER" 2>/dev/null || echo brak)"
  else
    state=running
    systemctl is-active --quiet "$HAPROXY_UNIT" || state=zatrzymany
  fi
  [[ "$state" == "running" ]] || printf 'haproxy\tHAProxy nie działa, więc żadna strona nie jest dostępna.\n'
  if [[ -n "$(tunnel_token)" && "$(docker container inspect -f '{{.State.Status}}' cloudflared 2>/dev/null)" != "running" ]]; then
    printf 'tunnel\tTunel Cloudflare nie działa.\n'
  fi

  if [[ -f "$PANEL_TUNNEL_DIR/compose.yaml" && "$(docker container inspect -f '{{.State.Status}}' "$PANEL_TUNNEL_NAME" 2>/dev/null)" != "running" ]]; then
    printf 'panel-tunnel\tTunel do panelu nie działa. Panel jest dostępny tylko przez SSH.\n'
  fi
  if [[ -n "$HAPROXY_CERT_DIR" ]] && command -v openssl >/dev/null 2>&1; then
    for pem in "$HAPROXY_CERT_DIR"/*.pem; do
      openssl x509 -noout -in "$pem" >/dev/null 2>&1 || continue
      openssl x509 -noout -checkend "$((CERT_ALERT_DAYS * 86400))" -in "$pem" >/dev/null 2>&1 \
        || printf 'cert:%s\tCertyfikat %s wygasa w ciągu %s dni.\n' "$(basename "$pem" .pem)" "$(basename "$pem" .pem)" "$CERT_ALERT_DAYS"
    done
  fi
  use="$(df -P "$BASE_DIR" | awk 'NR == 2 { sub(/%/, "", $5); print $5 }')"
  if [[ "${use:-0}" -ge "$DISK_ALERT_PERCENT" ]]; then
    printf 'disk\tDysk z danymi usług jest prawie pełny (co najmniej %s%%).\n' "$DISK_ALERT_PERCENT"
  fi
}

restart_count() { [[ ! -f "$STATE_DIR/restarts" ]] || meta_get "$STATE_DIR/restarts" "$1"; }

save_restart_counts() {
  local meta name
  {
    for meta in "$BASE_DIR"/*/"$META_NAME"; do
      if [[ -f "$meta" ]]; then meta_get "$meta" NAME; fi
    done
    for meta in "$STACKS_DIR"/*.conf; do
      if [[ -f "$meta" ]]; then stack_containers "$(meta_get "$meta" NAME)"; fi
    done
  } | while IFS= read -r name; do
    printf '%s=%s\n' "$name" "$(docker container inspect -f '{{.RestartCount}}' "$name" 2>/dev/null || echo 0)"
  done | write_file "$STATE_DIR/restarts" 600
}

# Wypisuje opisy z pliku $1, których kluczy nie ma w $2.
only_in_first() {
  # Porównanie FILENAME zamiast NR == FNR, bo drugi plik bywa pusty.
  awk -F '\t' -v known="$2" 'FILENAME == known { seen[$1] = 1; next } !($1 in seen) { print $2 }' "$2" "$1"
}

cmd_check() {
  local now="$WORK_DIR/problems" old="$STATE_DIR/problems" new fixed
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  [[ -f "$old" ]] || : >"$old"
  find_problems >"$now"
  # Chwilowe zakłócenie nie jest awarią: nowy problem musi się utrzymać.
  if [[ -n "$(only_in_first "$now" "$old")" ]]; then
    sleep 15
    find_problems >"$now"
  fi
  new="$(only_in_first "$now" "$old")"
  fixed="$(only_in_first "$old" "$now")"
  if [[ -s "$now" ]]; then cut -f2 "$now" | while IFS= read -r line; do warn "$line"; done; else log "Wszystko działa."; fi
  # Stan zapisujemy dopiero po wysłaniu, żeby nieudana wysyłka powtórzyła się przy następnym sprawdzeniu.
  if [[ -n "$new" ]]; then notify problem "$new" || exit 1; fi
  if [[ -n "$fixed" ]]; then notify ok "Już w porządku: $fixed" || exit 1; fi
  write_file "$old" 600 <"$now"
  save_restart_counts
}

cmd_notify_config() {
  python3 -I "$NOTIFY_HELPER" save >&2 || die "Ustawienia powiadomień nie zostały zapisane."
  if [[ -s "$NOTIFY_FILE" ]]; then
    systemctl enable --now docker-service-check.timer >&2 || die "Ustawienia zapisane, ale nie udało się włączyć sprawdzania co 2 minuty."
    log "Powiadomienia włączone. Usługi są sprawdzane co 2 minuty."
  else
    systemctl disable --now docker-service-check.timer >&2 || true
    log "Powiadomienia wyłączone."
  fi
}

cmd_notify_test() {
  [[ -s "$NOTIFY_FILE" ]] || die "Najpierw ustaw powiadomienia."
  notify ok "To jest wiadomość próbna. Powiadomienia działają." || die "Wiadomość próbna nie została wysłana."
  log "Wysłano wiadomość próbną."
}

# ============================================================================
# GRUPA DOCKER
# ============================================================================
# Wiersze: konto, czy należy do grupy (1/0). Zwykłe konta i wszyscy członkowie grupy.
docker_user_rows() {
  local group members gid
  group="$(getent group docker)" || die "Grupa docker nie istnieje."
  members=",${group##*:}," gid="$(cut -d: -f3 <<<"$group")"
  getent passwd | awk -F: -v m="$members" -v g="$gid" '{
    member = (index(m, "," $1 ",") || $4 == g) ? 1 : 0
    if (member || ($3 >= 1000 && $3 < 60000)) printf "%s\t%d\n", $1, member
  }' | sort
}

cmd_docker_users() {
  local rows
  rows="$(docker_user_rows)"
  if [[ $PORCELAIN -eq 1 ]]; then printf '%s\n' "$rows"; return 0; fi
  awk -F '\t' '$2 == 1 { print $1; found = 1 } END { if (!found) print "Grupa docker jest pusta." }' <<<"$rows"
}

require_account() {
  [[ "$DOCKER_USER" =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] || die "Nieprawidłowa nazwa konta: '$DOCKER_USER'"
  [[ "$DOCKER_USER" != "root" ]] || die "Root ma dostęp zawsze i nie wymaga grupy docker."
  getent passwd "$DOCKER_USER" >/dev/null || die "Na serwerze nie ma konta '$DOCKER_USER'."
}

is_docker_user() { docker_user_rows | grep -Fx "$DOCKER_USER"$'\t1' >/dev/null; }

cmd_docker_user_add() {
  local answer
  require_account
  if is_docker_user; then log "Konto '$DOCKER_USER' już należy do grupy docker."; return 0; fi
  if [[ $ASSUME_YES -eq 0 ]]; then
    is_interactive || die "Dodanie bez terminala wymaga opcji --yes."
    read -r -p "Grupa docker daje w praktyce uprawnienia roota. Wpisz nazwę konta, aby potwierdzić: " answer || die "Przerwano."
    [[ "$answer" == "$DOCKER_USER" ]] || die "Anulowano."
  fi
  usermod -aG docker "$DOCKER_USER"
  log "Dodano '$DOCKER_USER' do grupy docker. Zadziała po ponownym zalogowaniu tej osoby."
}

cmd_docker_user_remove() {
  require_account
  is_docker_user || die "Konto '$DOCKER_USER' nie należy do grupy docker."
  gpasswd -d "$DOCKER_USER" docker >/dev/null || die "Nie udało się usunąć '$DOCKER_USER' z grupy (może to jego grupa główna)."
  log "Usunięto '$DOCKER_USER' z grupy docker. Otwarte sesje tej osoby zachowują dostęp do wylogowania."
}

cmd_networks() {
  local net info
  printf '%-28s %-20s %-20s %s\n' SIEC GRUPA PODSIEC "DZIALAJACE KONTENERY"
  while IFS= read -r net; do
    [[ "$net" != "host" && "$net" != "none" ]] || continue
    info="$(network_info "$net")" || continue
    printf '%-28s %-20s %-20s %s\n' "$net" "$(cut -d'|' -f1 <<<"$info")" "$(cut -d'|' -f3 <<<"$info")" "$(cut -d'|' -f4 <<<"$info")"
  done < <(docker network ls --format '{{.Name}}')
}

# Wczytuje usługę tak, by write_meta i render_compose odtworzyły ją bez zmian.
load_for_rewrite() {
  load_existing
  if [[ "$MODE" == "subdomain" ]]; then PROTO="http"; fi
  if [[ -z "$GROUP" && -z "$NETWORK" ]]; then GROUP="$NAME"; fi
}

write_service_files() {
  render_compose | write_file "$(compose_file "$NAME")" 644 && write_meta
}

# set_link USŁUGA add|remove DRUGA: przepisuje .service.conf i compose.yaml bez ruszania kontenera.
set_link() (
  local other=$3 link kept=()
  NAME=$1 IMAGE="" MODE="" FQDN="" PORT="" EXT_PORT="" LOCAL_PORT="" PROTO="" RESTART="" SHELL_KIND=""
  ALIAS_NAME="" GROUP="" NETWORK="" TLS="" CLOUDFLARE="" ALIAS_USER="" ALIAS_SCOPE_ARG=""
  VOLUMES=() LINKS=()
  PINNED="" PREVIOUS_IMAGE="" MEMORY="" CPUS="" CF_ACCOUNT=""
  load_for_rewrite
  for link in ${LINKS[@]+"${LINKS[@]}"}; do
    if [[ "$link" != "$other" ]]; then kept+=("$link"); fi
  done
  if [[ "$2" == "add" ]]; then kept+=("$other"); fi
  LINKS=(${kept[@]+"${kept[@]}"})
  write_service_files
)

# Działające kontenery przepinamy na żywo, więc powiązanie nie powoduje przerwy.
connect_link() {
  docker container inspect "$2" >/dev/null 2>&1 || return 0
  docker network connect "$1" "$2" >&2
}

remove_link() {
  local net name
  net="$(link_network "$1" "$2")"
  for name in "$1" "$2"; do
    if [[ "$name" != "$EXCLUDE_NAME" ]]; then
      if [[ "$name" == "$1" ]]; then set_link "$1" remove "$2"; else set_link "$2" remove "$1"; fi
    fi
    docker network disconnect -f "$net" "$name" >/dev/null 2>&1 || true
  done
  docker network rm "$net" >/dev/null 2>&1 || warn "Sieć $net jest jeszcze używana i została."
}

parse_link_pair() {
  LINK_A="${LINK_PAIR%%:*}" LINK_B="${LINK_PAIR#*:}"
  [[ "$LINK_PAIR" == *:* ]] || die "Podaj dwie usługi w formacie A:B."
  require_service "$LINK_A"
  require_service "$LINK_B"
  [[ "$LINK_A" != "$LINK_B" ]] || die "Usługi nie można powiązać z nią samą."
}

has_link() { grep -Fxq "LINK=$2" "$(meta_file "$1")"; }

cmd_link() {
  local net group
  parse_link_pair
  if has_link "$LINK_A" "$LINK_B"; then log "Usługi '$LINK_A' i '$LINK_B' są już powiązane."; return 0; fi
  group="$(meta_get "$(meta_file "$LINK_A")" GROUP)"
  if [[ -n "$group" && "$group" == "$(meta_get "$(meta_file "$LINK_B")" GROUP)" ]]; then
    die "Usługi '$LINK_A' i '$LINK_B' są w tej samej grupie, więc już się widzą."
  fi
  net="$(link_network "$LINK_A" "$LINK_B")"
  ensure_link_network "$LINK_A" "$LINK_B"
  if ! { set_link "$LINK_A" add "$LINK_B" && set_link "$LINK_B" add "$LINK_A" \
    && connect_link "$net" "$LINK_A" && connect_link "$net" "$LINK_B"; }; then
    remove_link "$LINK_A" "$LINK_B"
    die "Nie udało się powiązać usług. Zmiany zostały cofnięte."
  fi
  log "Powiązano '$LINK_A' i '$LINK_B'. Łączą się ze sobą po nazwach usług."
}

cmd_unlink() {
  parse_link_pair
  has_link "$LINK_A" "$LINK_B" || die "Usługi '$LINK_A' i '$LINK_B' nie są powiązane."
  remove_link "$LINK_A" "$LINK_B"
  log "Usunięto powiązanie '$LINK_A' i '$LINK_B'."
}

cmd_links() {
  local meta name other
  for meta in "$BASE_DIR"/*/"$META_NAME"; do
    [[ -f "$meta" ]] || continue
    name="$(meta_get "$meta" NAME)"
    while IFS= read -r other; do
      if [[ "$other" == LINK=* && "$name" < "${other#LINK=}" ]]; then printf '%s <-> %s\n' "$name" "${other#LINK=}"; fi
    done <"$meta"
  done
}

cmd_network_create() {
  local net
  valid_name "$GROUP" || die "Nieprawidłowa nazwa grupy: '$GROUP'"
  [[ -z "$SUBNET" ]] || valid_subnet "$SUBNET" || die "Nieprawidłowa podsieć: '$SUBNET' (np. 10.50.1.0/24)"
  net="$(group_network "$GROUP")"
  ! docker network inspect "$net" >/dev/null 2>&1 || die "Sieć $net już istnieje."
  create_group_network "$GROUP" "$SUBNET" 1
}

cmd_network_remove() {
  local net info user
  valid_name "$GROUP" || die "Nieprawidłowa nazwa grupy: '$GROUP'"
  net="$(group_network "$GROUP")"
  info="$(network_info "$net")" || die "Sieć $net nie istnieje."
  [[ "${info%%|*}" == "$GROUP" ]] || die "Sieci $net nie utworzył docker-service."
  user="$(other_service_with GROUP "$GROUP")"
  user="${user:-$(other_service_with NETWORK "$net")}"
  [[ -z "$user" ]] || die "Sieci $net używa usługa '$user'."
  docker network rm "$net" >/dev/null || die "Docker nie usunął sieci $net (prawdopodobnie jest używana)."
  log "Usunięto sieć $net."
}

main() {
  parse_args "$@"
  require_root
  validate_settings
  require_commands
  if [[ "$ACTION" == "list" ]]; then cmd_list; return 0; fi
  if [[ "$ACTION" == "ports" ]]; then cmd_ports; return 0; fi
  if [[ "$ACTION" == "cloudflare-accounts" ]]; then cmd_cloudflare_accounts; return 0; fi
  if [[ "$ACTION" == "docker-users" ]]; then cmd_docker_users; return 0; fi
  if [[ "$ACTION" == "backups" ]]; then cmd_backups; return 0; fi
  if [[ "$ACTION" == "discover" ]]; then cmd_discover; return 0; fi
  if [[ "$ACTION" == "links" ]]; then cmd_links; return 0; fi
  if [[ "$ACTION" == "networks" ]]; then cmd_networks; return 0; fi

  trap 'on_error $? $LINENO' ERR
  trap on_exit EXIT
  trap 'exit 130' INT TERM
  # Trwająca operacja sama zatrzymuje usługi, więc sprawdzenie ją przeczekuje do następnego razu.
  if [[ "$ACTION" == "check" ]]; then
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 9>"$LOCK_FILE"
    flock -n 9 || { log "Trwa inna operacja, pomijam sprawdzenie."; return 0; }
  else
    acquire_lock
  fi
  make_work_dir
  case "$ACTION" in
    deploy) cmd_deploy ;;
    remove) cmd_remove ;;
    start|stop|restart) cmd_lifecycle ;;
    apply-env) cmd_apply_env ;;
    backup) cmd_backup ;;
    backup-all) cmd_backup_all ;;
    restore) cmd_restore ;;
    update) cmd_update ;;
    rollback) cmd_rollback ;;
    cloudflare-token) cmd_cloudflare_token ;;
    tunnel-token) cmd_tunnel_token ;;
    tunnel) cmd_tunnel ;;
    panel-tunnel) cmd_panel_tunnel ;;
    docker-user-add) cmd_docker_user_add ;;
    docker-user-remove) cmd_docker_user_remove ;;
    check) cmd_check ;;
    notify-config) cmd_notify_config ;;
    notify-test) cmd_notify_test ;;
    adopt) cmd_adopt ;;
    unadopt) cmd_unadopt ;;
    link) cmd_link ;;
    unlink) cmd_unlink ;;
    network-create) cmd_network_create ;;
    network-remove) cmd_network_remove ;;
    renew-certs) cmd_renew_certs ;;
    setup-haproxy-certs) cmd_setup_haproxy_certs ;;
    registry) cmd_registry ;;
    registry-gc) cmd_registry_gc ;;
  esac
}

main "$@"
