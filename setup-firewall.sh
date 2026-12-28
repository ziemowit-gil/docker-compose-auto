#!/usr/bin/env bash
# Konfiguruje ufw na Ubuntu i Debianie dla serwera z Dockerem.
# Nie włącza zapory: robisz to świadomie poleceniem "ufw enable".
set -euo pipefail
export LC_ALL=C

UFW_DIR="${UFW_DIR:-/etc/ufw}"
readonly BEGIN_MARK="# BEGIN docker-service"
readonly END_MARK="# END docker-service"
readonly COMMENT="docker-service"

INTERFACE="" SSH_PORTS="" WEB=1 REMOVE=0
ALLOW=()
WORK_DIR=""

log() { printf '[INFO] %s\n' "$*" >&2; }
die() { printf '[BŁĄD] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOT'
Użycie: docker-service-firewall [opcje]

  --allow PORT[@CIDR]   dodatkowy port TCP, opcjonalnie tylko z podanej sieci;
                        można powtarzać, np. --allow 5432@203.0.113.7/32
  --tunnel              ruch wchodzi tunelem Cloudflare, zamknij 80 i 443
  --ssh-port PORT       port SSH (domyślnie odczytany z sshd)
  --interface NAZWA     interfejs internetowy (domyślnie z trasy domyślnej)
  --remove              usuń reguły docker-service z ufw

Każde uruchomienie zastępuje poprzednie reguły docker-service, więc podawaj pełną listę.
EOT
}

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }

valid_cidr() {
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ || ( "$1" == *:* && "$1" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ) ]]
}

parse_args() {
  local port
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      --tunnel) WEB=0; shift; continue ;;
      --remove) REMOVE=1; shift; continue ;;
    esac
    [[ $# -ge 2 ]] || die "Nieznana opcja lub brak wartości: $1 (zobacz --help)"
    case "$1" in
      --allow)
        port="${2%%@*}"
        valid_port "$port" || die "Nieprawidłowy port: '$2'"
        [[ "$2" != *@* ]] || valid_cidr "${2#*@}" || die "Nieprawidłowa sieć: '$2'"
        ALLOW+=("$2") ;;
      --ssh-port) valid_port "$2" || die "Nieprawidłowy port SSH: '$2'"; SSH_PORTS=$2 ;;
      --interface) INTERFACE=$2 ;;
      *) die "Nieznana opcja: $1 (zobacz --help)" ;;
    esac
    shift 2
  done
}

detect_defaults() {
  if [[ -z "$SSH_PORTS" ]]; then
    SSH_PORTS="$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' || true)"
    SSH_PORTS="${SSH_PORTS:-22}"
  fi
  if [[ -z "$INTERFACE" ]]; then
    INTERFACE="$(ip route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
  fi
  [[ "$INTERFACE" =~ ^[a-zA-Z0-9_.@-]+$ ]] || die "Nie znam interfejsu internetowego. Podaj go przez --interface."
}

strip_block() {
  awk -v b="$BEGIN_MARK" -v e="$END_MARK" '$0 == b { skip = 1 } !skip { print } $0 == e { skip = 0 }' "$1"
}

# Porty publikowane przez Dockera omijają zwykłe reguły ufw. Ruch z internetu do
# kontenerów filtruje łańcuch DOCKER-USER; ctorigdstport to port sprzed przekierowania.
render_block() {
  local family=$1 rule from
  local match="-A DOCKER-USER -p tcp -m conntrack --ctstate NEW --ctorigdstport"
  cat <<EOT
$BEGIN_MARK
*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER ! -i $INTERFACE -j RETURN
EOT
  if [[ $WEB -eq 1 ]]; then printf '%s 80 -j RETURN\n%s 443 -j RETURN\n' "$match" "$match"; fi
  for rule in ${ALLOW[@]+"${ALLOW[@]}"}; do
    from=""
    if [[ "$rule" == *@* ]]; then
      from="${rule#*@}"
      if [[ "$from" == *:* ]]; then [[ "$family" == 6 ]] || continue; else [[ "$family" == 4 ]] || continue; fi
    fi
    printf '%s %s%s -j RETURN\n' "$match" "${rule%%@*}" "${from:+ -s $from}"
  done
  printf -- '-A DOCKER-USER -j DROP\nCOMMIT\n%s\n' "$END_MARK"
}

restore_files() {
  cat "$WORK_DIR/after.rules" >"$UFW_DIR/after.rules"
  cat "$WORK_DIR/after6.rules" >"$UFW_DIR/after6.rules"
}

update_files() {
  local family file
  for family in 4 6; do
    file="after.rules"
    if [[ $family == 6 ]]; then file="after6.rules"; fi
    cp -p "$UFW_DIR/$file" "$WORK_DIR/$file"
    strip_block "$UFW_DIR/$file" >"$WORK_DIR/$file.new"
    if [[ $REMOVE -eq 0 ]]; then
      render_block "$family" >"$WORK_DIR/block$family"
      if [[ $family == 4 ]]; then
        iptables-restore --test --noflush <"$WORK_DIR/block4" || die "iptables odrzucił reguły. Nic nie zmieniono."
      else
        ip6tables-restore --test --noflush <"$WORK_DIR/block6" || die "ip6tables odrzucił reguły. Nic nie zmieniono."
      fi
      cat "$WORK_DIR/block$family" >>"$WORK_DIR/$file.new"
    fi
  done
  cat "$WORK_DIR/after.rules.new" >"$UFW_DIR/after.rules"
  cat "$WORK_DIR/after6.rules.new" >"$UFW_DIR/after6.rules"
}

remove_old_rules() {
  local rule
  ufw show added >"$WORK_DIR/added"
  while IFS= read -r rule; do
    [[ "$rule" == "ufw "*" comment '$COMMENT'" ]] || continue
    rule="${rule#ufw }"
    # shellcheck disable=SC2086
    ufw delete ${rule% comment*} >/dev/null
  done <"$WORK_DIR/added"
}

add_rules() {
  local port rule
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  if [[ $WEB -eq 1 ]]; then
    ufw allow 80/tcp comment "$COMMENT" >/dev/null
    ufw allow 443/tcp comment "$COMMENT" >/dev/null
  fi
  for rule in ${ALLOW[@]+"${ALLOW[@]}"}; do
    port="${rule%%@*}"
    if [[ "$rule" == *@* ]]; then
      ufw allow from "${rule#*@}" to any port "$port" proto tcp comment "$COMMENT" >/dev/null
    else
      ufw allow "$port/tcp" comment "$COMMENT" >/dev/null
    fi
  done
}

main() {
  local port active=0
  parse_args "$@"
  [[ "$(id -u)" -eq 0 ]] || die "Uruchom przez sudo."
  command -v ufw >/dev/null 2>&1 || die "Brak ufw. Zainstaluj: apt install ufw"
  [[ -f "$UFW_DIR/after.rules" && -f "$UFW_DIR/after6.rules" ]] || die "Brak plików after.rules w $UFW_DIR."
  WORK_DIR="$(mktemp -d)"
  trap 'rm -rf "$WORK_DIR"' EXIT
  if [[ $REMOVE -eq 0 ]]; then detect_defaults; fi

  update_files
  if [[ $REMOVE -eq 0 ]]; then
    # SSH ma osobny komentarz, dlatego --remove nigdy go nie zamyka.
    for port in $SSH_PORTS; do ufw allow "$port/tcp" comment "ssh" >/dev/null; done
  fi
  remove_old_rules
  if [[ $REMOVE -eq 0 ]]; then add_rules; fi

  if ufw status | grep -q '^Status: active'; then
    active=1
    if ! ufw reload >/dev/null; then
      restore_files
      ufw reload >/dev/null || true
      die "ufw odrzucił reguły Dockera. Poprzednie pliki zostały przywrócone."
    fi
  fi

  if [[ $REMOVE -eq 1 ]]; then
    log "Usunięto reguły docker-service. Reguły w pamięci (DOCKER-USER) znikną po restarcie serwera."
    return 0
  fi
  log "SSH: $(tr '\n' ' ' <<<"$SSH_PORTS")| 80 i 443: $([[ $WEB -eq 1 ]] && echo otwarte || echo zamknięte) | dodatkowe: ${ALLOW[*]:-brak} | interfejs: $INTERFACE"
  if [[ $active -eq 1 ]]; then
    log "Zapora działa z nowymi regułami."
  else
    log "Zapora jest wyłączona. Sprawdź reguły: sudo ufw show added. Potem włącz ją: sudo ufw enable"
  fi
}

main "$@"
