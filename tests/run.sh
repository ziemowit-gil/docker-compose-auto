#!/usr/bin/env bash
# Testy na atrapach (bez Dockera, HAProxy i roota): bash tests/run.sh [część...]
# Części nie zależą od siebie i działają równolegle, każda we własnym katalogu.
set -uo pipefail
PARTS=(nginx webports core recovery frontend container networks tls ports firewall volumes links cfaccounts stacks internal limits notify update users backup cloudflare access paneltunnel panel operations account)

if [[ "${1:-}" != "--part" ]]; then
  [[ $# -eq 0 ]] || PARTS=("$@")
  LOGS="$(mktemp -d)"; trap 'rm -rf "$LOGS"' EXIT
  pids=() failed=0
  for part in "${PARTS[@]}"; do
    (SECONDS=0; bash "$0" --part "$part"; code=$?; echo "${part}: ${SECONDS} s" >&3; exit $code) >"$LOGS/$part" 2>&1 3>>"$LOGS/.czasy" &
    pids+=($!)
  done
  for i in "${!PARTS[@]}"; do
    wait "${pids[$i]}" || failed=1
    echo "== ${PARTS[$i]}"; cat "$LOGS/${PARTS[$i]}"
  done
  sort -t: -k2 -rn "$LOGS/.czasy" | head -4
  [[ $failed -eq 0 ]] && echo "Wszystkie testy przeszły."
  exit $failed
fi

ROOT="$(mktemp -d)"; export ROOT
trap 'rm -rf "$ROOT"' EXIT
source "$(dirname "$0")/env.sh"
FAILED=0
OUT="$ROOT/out"

ds() { bash "$DS" "$@" >"$OUT" 2>&1 </dev/null; }
check() { # check "opis" polecenie...
  local what=$1; shift
  if "$@"; then echo "ok    $what"; else echo "BŁĄD  $what"; sed 's/^/      /' "$OUT"; FAILED=1; fi
}
fails() { ! "$@"; }
count() { [[ "$(grep -c -- "$1" "$2")" -eq "$3" ]]; }
tree_hash() { (cd "$ROOT" && find haproxy opt profile.d dropin -type f -exec cksum {} + 2>/dev/null | sort); }

test_core() {
check "wdrożenie w trybie subdomain" ds --name web1 --image nginx:alpine --mode subdomain --domain App.example.com --port 80 --env "A=x y" --env 'PW=a$b'\''c'
check "wielkie litery w domenie znormalizowane" grep -q -- '-i -m str app.example.com$' "$HAPROXY_CONFD/00-docker-common.cfg"
check "domyślny wolumen" test -d "$BASE_DIR/web1/data"
check "wartości .env w apostrofach" grep -Fxq "PW='a\$b\\'c'" "$BASE_DIR/web1/.env"
check "sieć utworzona" test -f "$STUB_STATE/nets/haproxy_net"
check "pierwszy raz: drop-in i restart HAProxy" grep -q 'systemctl restart haproxy' "$STUB_STATE/calls"
check "wdrożenie w trybie port" ds -n pg1 -i postgres:16 -m port -e 5432 -p 5432 -v db:/var/lib/postgresql/data -v conf:/etc/x:ro
check "frontend tcp" grep -q 'bind \*:5432' "$HAPROXY_CONFD/pg1.cfg"
check "osobne porty lokalne" grep -q '127.0.0.1:20001:5432' "$BASE_DIR/pg1/compose.yaml"

before="$(tree_hash)"
check "wolumen odczytany z obrazu" ds -n auto1 --auto-volumes -i postgres:16 -m port -e 5499 -p 5432
check "ścieżka z obrazu" grep -q '"./data:/var/lib/postgresql/data"' "$BASE_DIR/auto1/compose.yaml"
check "kilka wolumenów o tej samej nazwie" ds -n auto2 --auto-volumes -i multi -m port -e 5498 -p 5432
check "różne katalogi" test -d "$BASE_DIR/auto2/data" -a -d "$BASE_DIR/auto2/b-data"
check "bez opcji zostaje data:/data" ds -n auto3 -i postgres:16 -m port -e 5497 -p 5432
check "domyślna ścieżka" grep -q '"./data:/data"' "$BASE_DIR/auto3/compose.yaml"
check "ręczne i automatyczne razem" ds -n auto4 --auto-volumes -i postgres:16 -m port -e 5496 -p 5432 -v conf:/etc/x:ro -v pg:/var/lib/postgresql/data
check "ta sama ścieżka tylko raz" count '/var/lib/postgresql/data' "$BASE_DIR/auto4/compose.yaml" 1
ds --remove auto3 --yes; ds --remove auto4 --yes; ds --remove auto1 --yes; ds --remove auto2 --yes
check "ponowne uruchomienie web1" ds --name web1 --image nginx:alpine --mode subdomain --domain app.example.com --port 80
check "ponowne uruchomienie pg1 tylko z nazwą" ds --name pg1
check "bez duplikatów w aliasach" count '^# BEGIN web1$' "$ALIAS_FILE_SYSTEM" 1
check "bez duplikatów w HAProxy" count 'use_backend bk_web1 ' "$HAPROXY_CONFD/00-docker-common.cfg" 1
check "pliki identyczne po ponowieniu" test "$(tree_hash | grep -v profile.d)" = "$(grep -v profile.d <<<"$before")"

check "zajęta domena odrzucona" fails ds -n web2 -i nginx -m subdomain -d app.example.com -p 80
check "zajęty port odrzucony" fails ds -n pg2 -i postgres:16 -m port -e 5432 -p 5432
check "zła nazwa odrzucona" fails ds -n ../etc -i nginx -m port -e 81 -p 80
check "nazwa pliku wspólnego odrzucona" fails ds -n 00-docker-common -i nginx -m port -e 81 -p 80
check "wolumen z .. odrzucony" fails ds -n web2 -i nginx -m port -e 81 -p 80 -v 'x:/a/../b'
check "brak opcji bez terminala" fails ds -n web2
mkdir "$BASE_DIR/obcy"; touch "$BASE_DIR/obcy/plik"
check "obcy katalog nietknięty" fails ds -n obcy -i nginx -m port -e 81 -p 80

check "alias kolidujący z poleceniem" ds -n sed -i nginx -m port -e 8081 -p 80
check "alias zastępczy" grep -q "^alias sed-sh=" "$ALIAS_FILE_SYSTEM"
touch "$STUB_STATE/no-bash"
check "obraz bez basha" ds -n alp -i alpine -m port -e 8082 -p 80
check "alias z /bin/sh" grep -q "alp /bin/sh'" "$ALIAS_FILE_SYSTEM"
rm "$STUB_STATE/no-bash"

}

test_recovery() {
ds -n web1 -i nginx:alpine -m subdomain -d app.example.com -p 80
ds -n pg1 -i postgres:16 -m port -e 5432 -p 5432 -v db:/var/lib/postgresql/data
mkdir "$BASE_DIR/obcy"; touch "$BASE_DIR/obcy/plik"
before="$(tree_hash)"
echo 0 >"$STUB_STATE/fail-haproxy"
check "błąd walidacji HAProxy przerywa nowe wdrożenie" fails ds -n bad -i nginx -m port -e 8083 -p 80
check "stan przywrócony (nowa usługa)" test "$(tree_hash)" = "$before"
check "katalog nowej usługi usunięty" fails test -e "$BASE_DIR/bad"
echo 0 >"$STUB_STATE/fail-haproxy"
check "błąd walidacji HAProxy przerywa aktualizację" fails ds -n web1 -i nginx:2 -d new.example.com
check "stan przywrócony (aktualizacja)" test "$(tree_hash)" = "$before"
rm "$STUB_STATE/fail-haproxy"
touch "$STUB_STATE/fail-reload"
check "błąd przeładowania" fails ds -n bad -i nginx -m port -e 8083 -p 80
check "stan przywrócony (przeładowanie)" test "$(tree_hash)" = "$before"
rm "$STUB_STATE/fail-reload"
touch "$STUB_STATE/fail-up"
check "błąd pobrania obrazu" fails ds -n bad -i nginx -m port -e 8083 -p 80
check "stan przywrócony (compose up)" test "$(tree_hash)" = "$before"
rm "$STUB_STATE/fail-up"

apply() { printf '%s' "$2" | bash "$DS" --apply-env "$1" >"$OUT" 2>&1; }
check "apply-env" apply web1 $'NEW=1\r\n'
check "nowe .env bez CR" test "$(cat "$BASE_DIR/web1/.env")" = "NEW=1"
check "błędne .env odrzucone" fails apply web1 'INVALID'
check "poprzednie .env przywrócone" test "$(cat "$BASE_DIR/web1/.env")" = "NEW=1"
check "stop" ds --stop web1
check "start" ds --start web1
check "restart" ds --restart web1
check "lista" ds --list
check "lista pokazuje usługę" grep -q 'web1.*running.*app.example.com' "$OUT"

check "usunięcie bez --yes odrzucone" fails ds --remove web1
check "usunięcie z --keep-data" ds --remove pg1 --yes --keep-data
check "dane zostały" test -d "$BASE_DIR/pg1/db"
check "ponowne wdrożenie na zachowanych danych" ds -n pg1 -i postgres:16 -m port -e 5432 -p 5432 -v db:/var/lib/postgresql/data
check "usunięcie z danymi" ds --remove web1 --yes
check "katalog usunięty" fails test -e "$BASE_DIR/web1"
check "HAProxy bez wpisu" fails grep -Rq web1 "$HAPROXY_CONFD"
check "alias usunięty" fails grep -q web1 "$ALIAS_FILE_SYSTEM"
check "usunięcie obcego katalogu odrzucone" fails ds --remove obcy --yes
}

test_frontend() {
printf '\nfrontend https_in\n    bind :80\n    bind :443 ssl crt /x.pem\n    default_backend old\n\nbackend old\n    server s 127.0.0.1:9\n' >>"$HAPROXY_CFG"
cp "$HAPROXY_CFG" "$ROOT/orig.cfg"
check "konflikt z istniejącym frontendem wykryty" fails ds -n web3 -i nginx -m subdomain -d w3.example.com -p 80
export HAPROXY_FRONTEND=https_in
check "wpis do istniejącego frontendu" ds -n web3 -i nginx -m subdomain -d w3.example.com -p 80
check "reguły w tym frontendzie" test "$(awk '/^backend old/{exit} /use_backend bk_web3/{print "x"}' "$HAPROXY_CFG")" = x
check "ponowienie bez duplikatów" ds -n web3
check "jeden blok" count '# BEGIN docker-service hosts' "$HAPROXY_CFG" 1
check "usunięcie" ds --remove web3 --yes
check "haproxy.cfg jak na początku" cmp -s "$HAPROXY_CFG" "$ROOT/orig.cfg"
export HAPROXY_FRONTEND=

export ALIAS_SCOPE=user SUDO_USER="$(/usr/bin/id -un)"
check "alias użytkownika" ds -n web4 -i nginx -m port -e 8090 -p 80
check "alias w ~/.bashrc.d" grep -q '^alias web4=' "$STUB_STATE/home/.bashrc.d/docker-aliases"
check "usunięcie aliasu użytkownika" ds --remove web4 --yes
check "alias zniknął" fails grep -q web4 "$STUB_STATE/home/.bashrc.d/docker-aliases"
}

test_container() {
export ALIAS_SCOPE=system HAPROXY_RUNTIME=container
cp "$TESTS/../haproxy/haproxy.cfg" "$HAPROXY_CFG"
check "tryb container: brak kontenera HAProxy" fails ds -n web5 -i nginx -m subdomain -d w5.example.com -p 80
echo running >"$STUB_STATE/containers/haproxy"; : >"$STUB_STATE/calls"
check "tryb container: subdomena" ds -n web5 -i nginx -m subdomain -d w5.example.com -p 80
check "serwer po nazwie kontenera" grep -q 'server web5 web5:80 check resolvers docker_dns' "$HAPROXY_CONFD/web5.cfg"
check "resolver Dockera" grep -q 'nameserver dns 127.0.0.11:53' "$HAPROXY_CONFD/00-docker-common.cfg"
check "bez portów na hoście" fails grep -q 'ports:' "$BASE_DIR/web5/compose.yaml"
check "przeładowanie sygnałem HUP" grep -q 'docker kill -s HUP haproxy' "$STUB_STATE/calls"
check "bez systemctl" fails grep -q systemctl "$STUB_STATE/calls"
check "niepublikowany port odrzucony" fails ds -n db5 -i postgres:16 -m port -e 5433 -p 5432
check "komunikat o ports" grep -q 'nie publikuje portu 5433' "$OUT"
echo 5433/tcp >"$STUB_STATE/published"
check "publikowany port" ds -n db5 -i postgres:16 -m port -e 5433 -p 5432
before="$(tree_hash)"; echo 0 >"$STUB_STATE/fail-haproxy"
check "błąd walidacji w kontenerze" fails ds -n bad -i nginx -m subdomain -d bad.example.com -p 80
check "stan przywrócony (container)" test "$(tree_hash)" = "$before"
rm "$STUB_STATE/fail-haproxy"
check "tryb container: usunięcie" ds --remove web5 --yes
}

test_networks() {
export HAPROXY_RUNTIME=container
cp "$TESTS/../haproxy/haproxy.cfg" "$HAPROXY_CFG"
mkdir -p "$STUB_STATE/containers"; echo running >"$STUB_STATE/containers/haproxy"
echo 5433/tcp >"$STUB_STATE/published"
ds -n db5 -i postgres:16 -m port -e 5433 -p 5432
nets() { ls "$STUB_STATE/nets" | tr '\n' ' '; }
subnet() { cut -d'|' -f3 "$STUB_STATE/nets/$1"; }
check "domyślnie grupa = usługa" ds -n shop -i nginx -m subdomain -d shop.example.com -p 80
check "sieć grupy utworzona" test -f "$STUB_STATE/nets/grp_shop"
check "sieć w compose" grep -q 'name: "grp_shop"' "$BASE_DIR/shop/compose.yaml"
check "zajęty port odrzucony" fails ds -n shopdb -i postgres:16 -m port -e 5433 -p 5432 --group shop
check "port zajęty przez db5 zgłoszony" grep -q "już używany przez usługę 'db5'" "$OUT"
ds --remove db5 --yes
check "druga usługa w grupie po zwolnieniu portu" ds -n shopdb -i postgres:16 -m port -e 5433 -p 5432 --group shop
check "druga grupa ma inną podsieć" ds -n cms -i nginx -m subdomain -d cms.example.com -p 80
check "podsieci różne" test "$(subnet grp_shop)" != "$(subnet grp_cms)"
check "zmiana grupy" ds -n cms --group shop
check "pusta sieć usunięta" fails test -f "$STUB_STATE/nets/grp_cms"
check "grupa zachowana przy ponowieniu" ds -n cms
check "nadal grp_shop" grep -q 'name: "grp_shop"' "$BASE_DIR/cms/compose.yaml"
check "własna podsieć" ds --network-create biuro --subnet 10.50.1.0/24
check "podsieć zapisana" test "$(subnet grp_biuro)" = 10.50.1.0/24
check "inna podsieć istniejącej grupy odrzucona" fails ds -n cms --group biuro --subnet 10.50.2.0/24
check "zła podsieć odrzucona" fails ds --network-create x1 --subnet 10.300.1.0/24
check "sieć używana nie do usunięcia" fails ds --network-remove shop
check "istniejąca sieć" ds -n cms --network grp_biuro
check "sieć używana przez --network nie do usunięcia" fails ds --network-remove biuro
check "nieistniejąca sieć odrzucona" fails ds -n cms --network brak
check "group i network razem odrzucone" fails ds -n cms --network grp_biuro --group shop
check "lista sieci" ds --networks
check "lista zawiera podsieć" grep -q 'grp_biuro.*10.50.1.0/24' "$OUT"
check "powrót do grupy" ds -n cms --group shop
check "sieć utworzona ręcznie zostaje" test -f "$STUB_STATE/nets/grp_biuro"
check "usunięcie nieużywanej sieci" ds --network-remove biuro
before="$(nets)"; echo 0 >"$STUB_STATE/fail-haproxy"
check "nieudane wdrożenie" fails ds -n bad -i nginx -m subdomain -d bad.example.com -p 80
rm "$STUB_STATE/fail-haproxy"
check "sieć po nieudanym wdrożeniu usunięta" test "$(nets)" = "$before"
}

test_tls() {
export HAPROXY_RUNTIME=container
cp "$TESTS/../haproxy/haproxy.cfg" "$HAPROXY_CFG"
mkdir -p "$STUB_STATE/containers"; echo running >"$STUB_STATE/containers/haproxy"
echo 5433/tcp >"$STUB_STATE/published"
ds -n shop -i nginx -m subdomain -d shop.example.com -p 80
ds -n cms -i nginx -m subdomain -d cms.example.com -p 80 --group shop
ds -n shopdb -i postgres:16 -m port -e 5433 -p 5432 --group shop
COMMON="$HAPROXY_CONFD/00-docker-common.cfg"
export HAPROXY_CERT_DIR="$ROOT/haproxy/certs" HAPROXY_TLS_CERT=/usr/local/etc/haproxy/certs/
mkdir -p "$HAPROXY_CERT_DIR"
check "--tls bez CERTBOT_EMAIL odrzucone" fails ds -n shop --tls
export CERTBOT_EMAIL=test@example.com
touch "$STUB_STATE/fail-certbot"
ds -n shop --tls; code=$?
check "błąd certbota daje kod 4" test "$code" -eq 4
check "bez certyfikatu nie ma przekierowania" fails grep -q 'redirect scheme' "$COMMON"
rm "$STUB_STATE/fail-certbot"
check "certyfikat" ds -n shop
check "PEM złożony" test "$(cat "$HAPROXY_CERT_DIR/shop.example.com.pem")" = $'CERT1\nKEY'
check "przekierowanie tylko dla domeny z certyfikatem" count 'redirect scheme' "$COMMON" 1
check "strict-sni" grep -q 'strict-sni' "$COMMON"
check "trasa ACME" grep -q 'use_backend bk_acme if acme' "$COMMON"
check "odnowienie bez zmian" ds --renew-certs
check "bez przeładowania" fails grep -q Odnowiono "$OUT"
touch "$STUB_STATE/renew-new"; echo 1 >"$STUB_STATE/fail-haproxy"
check "odrzucony certyfikat" fails ds --renew-certs
check "poprzedni PEM przywrócony" grep -q CERT1 "$HAPROXY_CERT_DIR/shop.example.com.pem"
rm "$STUB_STATE/fail-haproxy"
check "odnowienie" ds --renew-certs
check "nowy PEM" grep -q CERT2 "$HAPROXY_CERT_DIR/shop.example.com.pem"
check "--cloudflare" ds -n shop --cloudflare
check "lista adresów" grep -q '^10.209.0.10$' "$ROOT/haproxy/cloudflare-ips.lst"
check "IP klienta z nagłówka" grep -q 'set-src req.hdr(CF-Connecting-IP) if from_cf' "$HAPROXY_CONFD/shop.cfg"
check "bez pętli przekierowań" grep -q 'redirect.*X-Forwarded-Proto' "$COMMON"
check "ustawienie zachowane" ds -n shop
check "nadal Cloudflare" grep -q from_cf "$HAPROXY_CONFD/shop.cfg"
check "--no-cloudflare" ds -n shop --no-cloudflare
check "reguły Cloudflare usunięte" fails grep -q from_cf "$HAPROXY_CONFD/shop.cfg"
check "--no-alias" ds -n cms --no-alias
check "ponowienie bez opcji" ds -n cms
check "nadal bez aliasu" fails grep -q '^alias cms=' "$ALIAS_FILE_SYSTEM"
check "usunięcie z certyfikatem" ds --remove shop --yes
check "PEM usunięty" fails test -e "$HAPROXY_CERT_DIR/shop.example.com.pem"
ds --remove cms --yes; ds --remove shopdb --yes
check "sieć grupy usunięta z ostatnią usługą" fails test -f "$STUB_STATE/nets/grp_shop"
}

test_ports() {
export HAPROXY_RUNTIME=container
cp "$TESTS/../haproxy/haproxy.cfg" "$HAPROXY_CFG"
mkdir -p "$STUB_STATE/containers" "$HAPROXY_COMPOSE_DIR"; echo running >"$STUB_STATE/containers/haproxy"
cp "$TESTS/../haproxy/compose.yaml" "$HAPROXY_COMPOSE_DIR/"
OVERRIDE="$HAPROXY_COMPOSE_DIR/compose.override.yaml"
check "port publikowany automatycznie" ds -n db -i postgres:16 -m port -e 5432 -p 5432
check "wpis w override" grep -q '"5432:5432"' "$OVERRIDE"
check "bez fałszywych błędów" fails grep -q 'Nieoczekiwany' "$OUT"
check "zmiana portu zewnętrznego" ds -n db -e 5440
check "nowy port" grep -q '"5440:5440"' "$OVERRIDE"
check "stary port zamknięty" fails grep -q 5432 "$OVERRIDE"
check "zmiana portu wewnętrznego" ds -n db -p 5555
check "nowy cel" grep -q 'server db db:5555' "$HAPROXY_CONFD/db.cfg"
: >"$STUB_STATE/calls"
check "ponowienie" ds -n db
check "bez zmiany portów tylko HUP" fails grep -q 'up -d haproxy' "$STUB_STATE/calls"
check "zajęty port odrzucony" fails ds -n db2 -i postgres:16 -m port -e 5440 -p 5432
check "port 80 odrzucony" fails ds -n db2 -i postgres:16 -m port -e 80 -p 5432
before="$(tree_hash)$(cat "$OVERRIDE")"; echo 5441 >"$STUB_STATE/fail-haproxy-up"
check "HAProxy nie startuje z nowym portem" fails ds -n db -e 5441
check "poprzedni stan" test "$(tree_hash)$(cat "$OVERRIDE")" = "$before"
check "HAProxy znów działa" grep -q running "$STUB_STATE/containers/haproxy"
check "lista portów" ds --ports --porcelain
check "port usługi na liście" grep -q $'^5440\tservice\tdb\tdb:5555$' "$OUT"
check "port systemowy na liście" grep -q $'^22\tsystem\tsshd\t0.0.0.0$' "$OUT"
check "lista dla człowieka" ds --ports
sed -i.bak 's/# - "127.0.0.1:5432:5432"/- "127.0.0.1:5432:5432"/' "$HAPROXY_COMPOSE_DIR/compose.yaml"
check "port z compose.yaml ma pierwszeństwo" ds -n db -e 5432
check "bez duplikatu w override" fails test -e "$OVERRIDE"
check "usunięcie" ds --remove db --yes
}

test_firewall() {
fw() { bash "$TESTS/../setup-firewall.sh" "$@" >"$OUT" 2>&1; }
export UFW_DIR="$ROOT/ufw"; mkdir -p "$UFW_DIR"
printf '*filter\nCOMMIT\n' | tee "$UFW_DIR/after.rules" >"$UFW_DIR/after6.rules"
cp "$UFW_DIR/after.rules" "$ROOT/after.orig"
check "zapora" fw --allow 5432@203.0.113.7/32 --allow 8080
check "SSH otwarte" grep -q "allow 22/tcp comment 'ssh'" "$STUB_STATE/ufw"
check "reguła z CIDR" grep -q -- '--ctorigdstport 5432 -s 203.0.113.7/32 -j RETURN' "$UFW_DIR/after.rules"
check "CIDR IPv4 nie trafia do IPv6" fails grep -q 5432 "$UFW_DIR/after6.rules"
check "zapora nie włączona" fails grep -q 'ufw enable' "$STUB_STATE/calls"
check "ponowienie z --tunnel" fw --tunnel
check "80 zamknięte" fails grep -q '80' "$STUB_STATE/ufw"
check "jeden blok" count '# BEGIN docker-service' "$UFW_DIR/after.rules" 1
for bad in 99999 20:10 53/icmp 80@x 10000:/udp; do check "reguła $bad odrzucona" fails fw --allow $bad; done
printf '51.0.0.1:5070->5070/udp, 51.0.0.1:10000-10059->10000-10059/udp, 127.0.0.1:3500->80/tcp\n0.0.0.0:80->80/tcp, [::]:80->80/tcp\n5432/tcp\n' >"$STUB_STATE/docker-ports"
before="$(cat "$UFW_DIR/after.rules" "$STUB_STATE/ufw")"
check "pominięty port kontenera zatrzymuje skrypt" fails fw
check "gotowa podpowiedź" grep -q 'Dopisz: --allow 10000:10059/udp --allow 5070/udp (' "$OUT"
check "nic nie zmieniono" test "$(cat "$UFW_DIR/after.rules" "$STUB_STATE/ufw")" = "$before"
check "UDP i zakres" fw --allow 5070/udp --allow 10000:10059/udp@198.51.100.0/24
check "zakres w DOCKER-USER" grep -q -- '-p udp .*--ctorigdstport 10000:10059 -s 198.51.100.0/24 -j RETURN' "$UFW_DIR/after.rules"
check "zakres w ufw" grep -q 'allow from 198.51.100.0/24 to any port 10000:10059 proto udp' "$STUB_STATE/ufw"
check "świadoma blokada" fw --block-published
rm "$STUB_STATE/docker-ports"
printf "ufw limit 22/tcp comment 'SSH'\n" >"$STUB_STATE/ufw"
fw --tunnel; check "limit SSH nie zamieniony na allow" fails grep -q 'allow 22' "$STUB_STATE/ufw"
echo "ufw allow 22/tcp comment 'ssh'" >>"$STUB_STATE/ufw"
check "usunięcie zapory" fw --remove
check "after.rules jak na początku" cmp -s "$UFW_DIR/after.rules" "$ROOT/after.orig"
check "SSH nadal otwarte" grep -q "allow 22/tcp" "$STUB_STATE/ufw"
}

test_volumes() {
ds -n v1 -i nginx -m subdomain -d v1.example.com -p 80
echo dane >"$BASE_DIR/v1/data/plik"
Y="$BASE_DIR/v1/compose.yaml"
check "dodanie wolumenu" ds -n v1 --add-volume media:/srv/media:ro
check "oba w compose" test "$(grep -c '"./' "$Y")" -eq 2
check "katalog utworzony" test -d "$BASE_DIR/v1/media"
check "odpięcie wolumenu" ds -n v1 --detach-volume data
check "nie ma go w compose" fails grep -q '"./data' "$Y"
check "dane zostały" test -f "$BASE_DIR/v1/data/plik"
check "ta sama nazwa, nowa ścieżka" ds -n v1 --detach-volume media --add-volume media:/srv/nowe
check "nowa ścieżka" grep -q '"./media:/srv/nowe"' "$Y"
check "odpięcie ostatniego" ds -n v1 --detach-volume media
check "compose bez sekcji volumes" fails grep -q 'volumes:' "$Y"
check "ponowienie nie dodaje data:/data" ds -n v1
check "nadal bez wolumenów" fails grep -q 'volumes:' "$Y"
check "ponowne podpięcie danych" ds -n v1 --add-volume data:/data
check "nieistniejący wolumen odrzucony" fails ds -n v1 --detach-volume brak
check "ta sama ścieżka odrzucona" fails ds -n v1 --add-volume x:/data
check "ta sama nazwa odrzucona" fails ds -n v1 --add-volume data:/inna
touch "$STUB_STATE/fail-up"; before="$(tree_hash)"
check "błąd uruchomienia" fails ds -n v1 --add-volume x:/x
check "poprzedni compose przywrócony" test "$(tree_hash)" = "$before"
}

test_links() {
for n in a1 b1 c1; do ds -n $n -i nginx -m subdomain -d $n.example.com -p 80; done
before="$(tree_hash)"
check "powiązanie" ds --link b1:a1
check "sieć powiązania" test -f "$STUB_STATE/nets/lnk_a1.b1"
check "zapis po obu stronach" test "$(grep -h LINK= "$BASE_DIR/a1/.service.conf" "$BASE_DIR/b1/.service.conf" | tr '\n' ' ')" = "LINK=b1 LINK=a1 "
check "sieć w compose" grep -q 'name: "lnk_a1.b1"' "$BASE_DIR/a1/compose.yaml"
check "bez odtwarzania kontenera" fails grep -q 'up -d' <(tail -20 "$STUB_STATE/calls")
check "ponowienie" ds --link a1:b1
check "jeden wpis" count LINK=b1 "$BASE_DIR/a1/.service.conf" 1
check "aktualizacja zachowuje powiązanie" ds -n a1 -i nginx:2
check "nadal powiązane" grep -q LINK=b1 "$BASE_DIR/a1/.service.conf"
ds -n a1 -i nginx
check "lista" ds --links
check "para na liście" grep -qx 'a1 <-> b1' "$OUT"
check "z samą sobą odrzucone" fails ds --link a1:a1
check "nieistniejąca usługa odrzucona" fails ds --link a1:brak
ds --unlink a1:b1; before="$(tree_hash | grep -v profile.d)"; ds --link a1:b1
check "usunięcie powiązania" ds --unlink a1:b1
check "stan jak przed powiązaniem" test "$(tree_hash | grep -v profile.d)" = "$before"
check "sieć usunięta" fails test -f "$STUB_STATE/nets/lnk_a1.b1"
touch "$STUB_STATE/fail-connect"
check "błąd podłączenia" fails ds --link a1:b1
check "zmiany cofnięte" test "$(tree_hash | grep -v profile.d)" = "$before"
rm "$STUB_STATE/fail-connect"
ds --link a1:b1; ds --link a1:c1
check "usunięcie powiązanej usługi" ds --remove a1 --yes
check "druga strona posprzątana" fails grep -Rq 'LINK=\|lnk_' "$BASE_DIR"
ds -n c1 --group b1
check "ta sama grupa odrzucona" fails ds --link b1:c1
}

test_internal() {
Y="$BASE_DIR/db/compose.yaml"
check "usługa wewnętrzna bez HAProxy" ds -n db -i postgres:16 -m internal
check "HAProxy nietknięty" fails test -e "$HAPROXY_CONFD"
check "poza siecią wspólną" fails grep -q haproxy_net "$Y"
check "bez portów" fails grep -q 'ports:' "$Y"
check "w sieci grupy" grep -q 'name: "grp_db"' "$Y"
ds -n web -i nginx -m subdomain -d web.example.com -p 80
check "powiązanie z usługą WWW" ds --link web:db
check "nadal poza siecią wspólną" fails grep -q haproxy_net "$Y"
check "ponowienie" ds -n db
check "sieć wspólna odrzucona" fails ds -n db --network haproxy_net
check "zmiana na port" ds -n db -m port -e 5432 -p 5432
check "wpis w HAProxy" test -f "$HAPROXY_CONFD/db.cfg"
check "powrót do wewnętrznej" ds -n db -m internal
check "wpis usunięty" fails test -e "$HAPROXY_CONFD/db.cfg"
check "port zwolniony" ds -n inna -i nginx -m port -e 5432 -p 80
check "lista" ds --list
check "na liście jako wewnętrzna" grep -q 'db .*wewnetrzna' "$OUT"
check "domena zmieniona na wewnętrzną" ds -n web -m internal
check "reguła domeny usunięta" fails grep -q web.example.com "$HAPROXY_CONFD/00-docker-common.cfg"
check "usunięcie" ds --remove db --yes
}

test_update() {
Y="$BASE_DIR/app/compose.yaml"
ds -n app -i nginx:1 -m subdomain -d app.example.com -p 80
check "brak nowszej wersji" ds --update app
check "komunikat" grep -q 'ma już najnowszą' "$OUT"
check "powrót bez poprzedniej wersji odrzucony" fails ds --rollback app
echo sha-2 >"$STUB_STATE/image-id"
check "aktualizacja" ds --update app
check "działa nowa" grep -q sha-2 "$STUB_STATE/run-app"
check "poprzednia zachowana" grep -q sha-1 "$STUB_STATE/tag-app"
check "powrót" ds --rollback app
check "działa poprzednia" grep -q sha-1 "$STUB_STATE/run-app"
check "zmiana ustawień nie gubi przypięcia" ds -n app -p 81
check "nadal poprzednia" grep -q 'image: "docker-service-rollback:app"' "$Y"
check "drugi powrót odrzucony" fails ds --rollback app
check "ponowna aktualizacja" ds --update app
check "znów nowa" grep -q 'image: "nginx:1"' "$Y"
check "poprzednia to nadal sha-1" grep -q sha-1 "$STUB_STATE/tag-app"
echo sha-zly >"$STUB_STATE/image-id"
check "niedziałająca wersja" fails ds --update app --image nginx:zly
check "automatyczny powrót" grep -q sha-2 "$STUB_STATE/run-app"
echo sha-3 >"$STUB_STATE/image-id"
check "aktualizacja z kopią" ds --update app --image nginx:3 --backup-first
check "kopia powstała" test "$(ls "$SERVICE_BACKUP_DIR/app" | wc -l)" -eq 1
echo sha-4 >"$STUB_STATE/image-id"
check "zmiana obrazu przez --name" ds -n app -i nginx:4
check "też zachowuje poprzednią" grep -q sha-3 "$STUB_STATE/tag-app"
before="$(tree_hash)"; touch "$STUB_STATE/fail-pull"
check "błąd pobrania" fails ds --update app --image nginx:5
check "nic nie zmieniono" test "$(tree_hash)" = "$before"
rm "$STUB_STATE/fail-pull"
check "usunięcie" ds --remove app --yes
check "tag posprzątany" fails test -e "$STUB_STATE/tag-app"
}

test_webports() {
echo '80 nginx' >"$STUB_STATE/listening"
check "port 80 zajęty przez nginx" fails ds -n web -i nginx -m subdomain -d w.example.com -p 80
check "podpowiedź z nazwą programu" grep -q 'Port 80 zajmuje już inny program (nginx).*PROXY=nginx' "$OUT"
check "HAProxy nie ruszony" fails grep -Eq 'systemctl (restart|reload)' "$STUB_STATE/calls"
check "nic nie zostało" fails test -e "$BASE_DIR/web"
check "usługa na porcie nadal możliwa" ds -n db -i postgres:16 -m port -e 5432 -p 5432
check "bez prób zajęcia portu 80" fails grep -q 'bind.*:80$' "$HAPROXY_CONFD/00-docker-common.cfg"
: >"$STUB_STATE/listening"
check "wolny port 80" ds -n web -i nginx -m subdomain -d w.example.com -p 80
echo '80 haproxy' >"$STUB_STATE/listening"
check "własny HAProxy nie blokuje" ds -n web2 -i nginx -m subdomain -d w2.example.com -p 80
echo '443 nginx' >>"$STUB_STATE/listening"
check "port 443 zajęty" fails env HAPROXY_TLS_CERT=/x.pem bash "$DS" -n web3 -i nginx -m subdomain -d w3.example.com -p 80
printf '\nfrontend turn\n    mode tcp\n    bind *:8443\n' >>"$HAPROXY_CFG"
check "frontend tcp odrzucony" fails env HAPROXY_FRONTEND=turn bash "$DS" -n web4 -i nginx -m subdomain -d w4.example.com -p 80
}

test_nginx() {
export PROXY=nginx HAPROXY_CERT_DIR="$ROOT/certs" CERTBOT_EMAIL=test@example.com CLOUDFLARE_IPS_FILE="$ROOT/cf.lst"
mkdir -p "$NGINX_CONFD" "$ROOT/nginx/sites"
printf 'server {\n  listen 80;\n  server_name stara.example.com www.stara.example.com;\n}\n' >"$ROOT/nginx/sites/stara"
echo '80 nginx' >"$STUB_STATE/listening"
C="$NGINX_CONFD/docker-service-web.conf"
check "strona za nginx" ds -n web -i nginx -m subdomain -d w.example.com -p 80
check "przekazanie do kontenera" grep -q 'proxy_pass http://127.0.0.1:20000;' "$C"
check "HAProxy nietknięty" fails grep -q 'systemctl.*haproxy' "$STUB_STATE/calls"
check "tylko przeładowanie nginx" grep -q 'systemctl reload nginx' "$STUB_STATE/calls"
check "bez sieci wspólnej" fails grep -q haproxy_net "$BASE_DIR/web/compose.yaml"
check "bez HTTPS przed certyfikatem" count 'server_name' "$C" 1
before="$(cat "$C")"; check "ponowienie" ds -n web; check "plik bez zmian" test "$(cat "$C")" = "$before"
check "zajęta domena odrzucona" fails ds -n web2 -i nginx -m subdomain -d www.stara.example.com -p 80
check "wskazany plik" grep -q 'nginx/sites/stara' "$OUT"
check "certyfikat" ds -n web --tls
check "blok HTTPS" grep -q "ssl_certificate $ROOT/certs/w.example.com.pem;" "$C"
check "przekierowanie z HTTP" grep -Fq 'return 301 https://$host$request_uri' "$C"
touch "$STUB_STATE/renew-new"; check "odnowienie" ds --renew-certs; check "nowy PEM" grep -q CERT2 "$ROOT/certs/w.example.com.pem"
check "Cloudflare" ds -n web --cloudflare
check "adres klienta z Cloudflare" grep -q 'real_ip_header CF-Connecting-IP' "$C"
check "lista zaufanych adresów" grep -q 'set_real_ip_from 173.245.48.0/20;' "$C"
ds -n web --no-cloudflare
echo 0 >"$STUB_STATE/fail-nginx"; before="$(cat "$C")"
check "odrzucona konfiguracja" fails ds -n web -d nowa.example.com
check "poprzednia przywrócona" test "$(cat "$C")" = "$before"
rm "$STUB_STATE/fail-nginx"
check "baza na porcie bez proxy" ds -n db -i postgres:16 -m port -e 5432 -p 5432
check "port publikuje Docker" grep -q '"5432:5432"' "$BASE_DIR/db/compose.yaml"
check "zmiana na wewnętrzną" ds -n db -m internal
check "port zamknięty" fails grep -q 'ports:' "$BASE_DIR/db/compose.yaml"
check "powiązanie" ds --link web:db
check "sprawdzenie" ds --check

export NGINX_HTTPS_LISTEN='127.0.0.1:82 proxy_protocol;127.0.0.1:81 proxy_protocol'
printf 'frontend f\n  bind *:443,:::443 ssl crt /etc/haproxy/a.pem alpn h2\n' >"$HAPROXY_CFG"
check "TLS bez katalogu w HAProxy odrzucone" fails ds -n bbb -i nginx -m subdomain -d b.example.com -p 80 --tls
check "instrukcja" grep -q -- '--setup-haproxy-certs' "$OUT"
touch "$STUB_STATE/fail-reload"; before="$(cat "$HAPROXY_CFG")"
check "nieudane przeładowanie HAProxy" fails ds --setup-haproxy-certs
check "haproxy.cfg przywrócony" test "$(cat "$HAPROXY_CFG")" = "$before"
rm "$STUB_STATE/fail-reload"
check "podpięcie certyfikatów" ds --setup-haproxy-certs
check "domyślny certyfikat nadal pierwszy" grep -q "ssl crt /etc/haproxy/a.pem crt $ROOT/certs/ alpn h2" "$HAPROXY_CFG"
check "ponowienie" ds --setup-haproxy-certs
check "bez duplikatu" test "$(grep -o "crt $ROOT/certs/" "$HAPROXY_CFG" | wc -l)" -eq 1
check "TLS w HAProxy przed nginx" ds -n bbb -i nginx -m subdomain -d b.example.com -p 80 --tls
B="$NGINX_CONFD/docker-service-bbb.conf"
check "nasłuch z proxy_protocol" grep -q 'listen 127.0.0.1:81 proxy_protocol;' "$B"
check "bez certyfikatu w nginx" fails grep -q ssl_certificate "$B"
check "adres klienta z proxy_protocol" grep -q 'real_ip_header proxy_protocol' "$B"
check "HAProxy tylko przeładowany" test "$(grep -c 'systemctl reload haproxy' "$STUB_STATE/calls")" -ge 1 -a "$(grep -c 'systemctl restart haproxy' "$STUB_STATE/calls")" -eq 0
check "haproxy.cfg bez zmian" grep -q "a.pem crt $ROOT/certs/ alpn" "$HAPROXY_CFG"
check "Cloudflare za proxy_protocol" ds -n bbb --cloudflare
O="$NGINX_CONFD/docker-service-00-common.conf"
check "zaufane tylko adresy Cloudflare" grep -q '^    173.245.48.0/20 1;$' "$O"
check "adres klienta z nagłówka" test "$(grep -c 'X-Real-IP $docker_service_client;' "$B")" -eq 1
check "bez drugiego real_ip_header w bloku HTTPS" test "$(sed -n '/proxy_protocol;/,$p' "$B" | grep -c real_ip_header)" -eq 1
check "Cloudflare bez certyfikatu" ds -n cfb -i nginx -m subdomain -d cfb.example.com -p 80 --cloudflare
check "ruch HTTPS nie trafi do obcej strony" grep -q 'listen 127.0.0.1:81 proxy_protocol;' "$NGINX_CONFD/docker-service-cfb.conf"
check "usunięcie" ds --remove cfb --yes
check "inna usługa zachowuje listę" ds -n web
check "nadal zaufane" grep -q '173.245.48.0/20 1;' "$O"
ds -n bbb --no-cloudflare
cp "$HAPROXY_CFG" "$ROOT/dobry.cfg"; sed -i.bak "s# crt $ROOT/certs/##" "$HAPROXY_CFG"
ds --check; check "alert po nadpisaniu haproxy.cfg" grep -q 'przestał czytać certyfikaty dks' "$OUT"
cp "$ROOT/dobry.cfg" "$HAPROXY_CFG"
check "usunięcie" ds --remove bbb --yes
check "plik usunięty" fails test -e "$B"
check "cudza strona nietknięta" test -f "$ROOT/nginx/sites/stara"
}

test_limits() {
Y="$BASE_DIR/app/compose.yaml"
check "limity" ds -n app -i nginx -m subdomain -d app.example.com -p 80 --memory 512m --cpus 1.5
check "pamięć w compose" grep -q '^    mem_limit: 512m$' "$Y"
check "procesor w compose" grep -q '^    cpus: 1.5$' "$Y"
check "ponowienie" ds -n app
check "limity zostają" grep -q 'mem_limit: 512m' "$Y"
check "zmiana jednego" ds -n app --memory 1g
check "drugi bez zmian" grep -q 'cpus: 1.5' "$Y"
ds -n db -i postgres:16 -m internal; ds --link app:db
check "powiązanie nie gubi limitów" grep -q 'mem_limit: 1g' "$Y"
check "usunięcie limitów" ds -n app --memory 0 --cpus 0
check "bez limitów" fails grep -Eq 'mem_limit|cpus' "$Y"
for bad in "--memory 5m" "--memory 1t" "--memory abc" "--cpus 0.0" "--cpus -1" "--cpus 1,5"; do
  check "odrzucone $bad" fails ds -n app $bad
done
}

test_notify() {
M="$ROOT/wiadomosci"; : >"$M"
python3 -B "$TESTS/fake_webhook.py" "$M" "$ROOT/hook.port" & trap "kill $!; rm -rf '$ROOT'" EXIT
for _ in $(seq 100); do [[ -s "$ROOT/hook.port" ]] && break; /bin/sleep 0.1; done
H="http://127.0.0.1:$(cat "$ROOT/hook.port")"
config() { printf '%s' "$1" | bash "$DS" --notify-config >"$OUT" 2>&1; }
A="$STUB_STATE/containers/app"
ds -n app -i nginx -m subdomain -d app.example.com -p 80
ds -n db -i postgres:16 -m internal
check "sprawdzenie bez ustawionych powiadomień" ds --check
check "test bez ustawień odrzucony" fails ds --notify-test
check "zły adres odrzucony" fails config '{"webhook":{"type":"slack","url":"http://example.com/x"}}'
check "zły JSON odrzucony" fails config 'abc'
check "ustawienie webhooka" config "{\"webhook\":{\"type\":\"ntfy\",\"url\":\"$H/temat\"}}"
check "plik tylko dla roota" test "$(ls -l "$NOTIFY_FILE" | cut -c1-10)" = "-rw-------"
check "włączony timer" grep -q 'enable --now docker-service-check.timer' "$STUB_STATE/calls"
check "wiadomość próbna" ds --notify-test
check "dotarła" grep -q '^/temat default .*' "$M"; : >"$M"
ds --check; check "bez problemów cisza" test ! -s "$M"
echo exited >"$A"; echo true >"$STUB_STATE/oom-app"
check "awaria" ds --check
check "powiadomienie z przyczyną" grep -q 'Usługa app nie działa (stan: exited, zabrakło jej pamięci)' "$M"
: >"$M"; ds --check; check "bez powtórek" test ! -s "$M"
echo running >"$A"; rm "$STUB_STATE/oom-app"
ds --check; check "powiadomienie o powrocie" grep -q 'Już w porządku: Usługa app' "$M"
: >"$M"; ds --stop app; ds --check; check "celowe zatrzymanie nie alarmuje" test ! -s "$M"
ds --start app; echo exited >"$A"; ds --check; check "po starcie znów pilnowana" grep -q 'app nie działa' "$M"
echo running >"$A"; ds --check; : >"$M"
echo 3 >"$STUB_STATE/restarts-app"; ds --check; check "samoczynne restarty" grep -q 'sama się restartuje (3 razy' "$M"
: >"$M"; ds --check; check "ustabilizowana" grep -q 'Już w porządku' "$M"
echo unhealthy >"$STUB_STATE/health-app"; ds --check; check "test stanu" grep -q 'test stanu zgłasza błąd' "$M"
rm "$STUB_STATE/health-app"; ds --check; : >"$M"
export HAPROXY_CERT_DIR="$ROOT/certs" HAPROXY_TLS_CERT=/c/; mkdir -p "$HAPROXY_CERT_DIR"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$ROOT/k" -out "$HAPROXY_CERT_DIR/app.example.com.pem" -days 5 -subj /CN=x >/dev/null 2>&1
ds --check; check "kończący się certyfikat" grep -q 'Certyfikat app.example.com wygasa' "$M"
: >"$M"; DISK_ALERT_PERCENT=0 ds --check; check "pełny dysk" grep -q 'Dysk z danymi' "$M"
ds --check; : >"$M"
config "{\"webhook\":{\"type\":\"json\",\"url\":\"$H/blad\"}}"
echo exited >"$A"; check "nieudana wysyłka zgłoszona" fails ds --check
config "{\"webhook\":{\"type\":\"slack\",\"url\":\"$H/slack\"}}"
ds --check; check "ponowiona następnym razem" grep -q '^/slack - {"text": ' "$M"
echo running >"$A"; : >"$M"; chmod 500 "$SERVICE_BACKUP_DIR" 2>/dev/null || { mkdir -p "$SERVICE_BACKUP_DIR"; }
rm -rf "$SERVICE_BACKUP_DIR"; : >"$SERVICE_BACKUP_DIR"
ds --backup-all; check "nieudana kopia" grep -q 'kopii zapasowej: app db' <(python3 -c 'import sys;print(open(sys.argv[1]).read().encode().decode("unicode_escape"))' "$M")
check "wyłączenie" config '{"webhook":null}'
check "ustawienia usunięte" fails test -e "$NOTIFY_FILE"
check "e-mail" python3 -B "$TESTS/notify_test.py"
}

test_cfaccounts() {
cf_setup
stdin() { local text=$1; shift; printf '%s' "$text" | bash "$DS" "$@" >"$OUT" 2>&1; }
check "pierwsze konto" stdin dobry-token-o-pelnej-dlugosci --cloudflare-token --cf-account fundacja
check "drugie konto" stdin drugi-token-o-pelnej-dlugosci --cloudflare-token --cf-account prywatne
check "zła nazwa konta odrzucona" fails stdin dobry-token-o-pelnej-dlugosci --cloudflare-token --cf-account ../x
check "tokeny tylko dla roota" test "$(ls -l "$CLOUDFLARE_ACCOUNTS_DIR"/*.token | cut -c1-10 | sort -u)" = "-rw-------"
check "domeny zapisane dla panelu" test "$(cat "$CLOUDFLARE_ACCOUNTS_DIR/prywatne.domains")" = "example.net, example.org"
check "lista kont" ds --cloudflare-accounts
check "obie na liście" test "$(grep -cE '^(fundacja +Domeny: example.com|prywatne +Domeny: example.net, example.org)$' "$OUT")" -eq 2
check "dobór konta po domenie" ds -n aa -i nginx -m subdomain -d a.example.net -p 80 --cloudflare
check "rekord na właściwym koncie" grep -q '"A 203.0.113.9 a.example.net True docker-service"' "$CF"
check "konto zapamiętane" grep -qx CF_ACCOUNT=prywatne "$BASE_DIR/aa/.service.conf"
check "wybrane konto" ds -n bb -i nginx -m subdomain -d b.example.com -p 80 --cloudflare --cf-account fundacja
check "certyfikat z tokenem tego konta" ds -n bb --tls
check "poświadczenia konta" grep -q -- '--dns-cloudflare-credentials /cloudflare/fundacja.ini.* -d b.example.com' "$STUB_STATE/calls"
check "konto bez tej domeny odrzucone" fails ds -n cc -i nginx -m subdomain -d c.example.com -p 80 --cloudflare --cf-account prywatne
check "nic nie powstało" fails test -e "$BASE_DIR/cc"
check "nieznane konto odrzucone" fails ds -n cc -i nginx -m subdomain -d c.example.com -p 80 --cloudflare --cf-account brak
ds -n dd -i nginx -m subdomain -d d.example.edu -p 80 --cloudflare; code=$?
check "domena spoza obu kont: usługa działa, kod 5" test "$code" -eq 5
check "zmiana domeny dobiera drugie konto" ds -n bb -d b.example.org
check "nowe konto" grep -qx CF_ACCOUNT=prywatne "$BASE_DIR/bb/.service.conf"
check "stary rekord usunięty na pierwszym koncie" fails grep -q 'b.example.com' "$CF"
check "używane konto nie do usunięcia" fails stdin "" --cloudflare-token --cf-account prywatne
G="$(printf 'a%.0s' $(seq 37))"
check "klucz globalny bez e-maila odrzucony" fails stdin "$G" --cloudflare-token --cf-account globalne --yes
check "ostrzeżenie przed zapisem" grep -q 'pełną władzę nad całym kontem' "$OUT"
check "zły e-mail do klucza" fails stdin "$G" --cloudflare-token --cf-account globalne --cf-email inny@example.com --yes
check "nic nie zapisano" fails test -e "$CLOUDFLARE_ACCOUNTS_DIR/globalne.token"
check "klucz globalny po potwierdzeniu" stdin "$G" --cloudflare-token --cf-account globalne --cf-email ja@example.com --yes
check "ostrzega także z --yes" grep -q 'pełną władzę nad całym kontem' "$OUT"
check "usługa na koncie z kluczem globalnym" ds -n gg -i nginx -m subdomain -d g.example.net -p 80 --cloudflare --tls --cf-account globalne
check "poświadczenia certbota" test "$(tr '\n' ' ' <"$CERTBOT_CLOUDFLARE_DIR/globalne.ini")" = "dns_cloudflare_email = ja@example.com dns_cloudflare_api_key = $G "
check "klucz nie trafia do argumentów" fails grep -q "$G" "$STUB_STATE/calls"
ds --remove gg --yes
check "nieużywane do usunięcia" stdin "" --cloudflare-token --cf-account fundacja
check "drugie zostało" test -s "$CLOUDFLARE_ACCOUNTS_DIR/prywatne.token"
stdin "$(printf '{"a":"%032d","t":"11111111-2222-3333-4444-555555555555","s":"x"}' 7 | base64 | tr -d '\n')" --tunnel-token
ds --tunnel on; code=$?
check "tunel innego konta: jasny błąd" test "$code" -eq 5
check "komunikat" grep -q 'Tunel należy do innego konta' "$OUT"
check "działający rekord nietknięty" grep -q '"A 203.0.113.9 a.example.net' "$CF"
check "usunięcie" ds --remove aa --yes
check "rekord usunięty" fails grep -q 'a.example.net' "$CF"
}

test_stacks() {
C="$STUB_STATE/containers"; mkdir -p "$C"
for n in crm crm-db crm-migrate; do echo running >"$C/$n"; echo crm >"$STUB_STATE/project-$n"; done
echo exited >"$C/crm-migrate"; echo no >"$STUB_STATE/policy-crm-migrate"
echo running >"$C/office"; echo exited >"$C/stary"
ds -n app -i nginx -m internal
check "wykrywanie" ds --discover --porcelain
check "zestaw i kontenery, bez usług dks" test "$(tr '\t\n' '= ' <"$OUT")" = "container=office=1 container=stary=1 project=crm=3 "
: >"$STUB_STATE/calls"
check "dodanie zestawu" ds --adopt crm --url https://crm.example.com
check "dodanie kontenera" ds --adopt office
check "nic nie zatrzymano ani nie odtworzono" fails grep -Eq 'docker (compose .*(up|stop|restart|start|down)|stop|start|restart|rm)' "$STUB_STATE/calls"
check "nieistniejący odrzucony" fails ds --adopt brak
check "usługa dks odrzucona" fails ds --adopt app
check "zły adres odrzucony" fails ds --adopt crm --url 'javascript:alert(1)'
check "adres zachowany" grep -qx 'URL=https://crm.example.com' "$STACKS_DIR/crm.conf"
check "na liście" ds --list; check "z oznaczeniem" grep -Eq '^crm +running +https://crm.example.com +\(zestaw\)' "$OUT"
check "zakończona migracja nie jest awarią" ds --check; check "spokój" grep -q 'Wszystko działa' "$OUT"
echo exited >"$C/crm-db"; ds --check
check "alert o kontenerze zestawu" grep -q 'Zestaw crm: kontener crm-db nie działa' "$OUT"
echo running >"$C/crm-db"
check "zatrzymanie zestawu" ds --stop crm
check "wszystkie kontenery stoją" test "$(cat "$C/crm" "$C/crm-db" | sort -u)" = exited
check "celowe zatrzymanie bez alertu" ds --check; check "nadal spokój" grep -q 'Wszystko działa' "$OUT"
check "start zestawu" ds --start crm
check "działa" test "$(cat "$C/crm" "$C/crm-db" | sort -u)" = running
check "restart kontenera" ds --restart office
check "zatrzymany przed dodaniem nie alarmuje" ds --adopt stary; ds --check; check "cisza" grep -q 'Wszystko działa' "$OUT"
check "ukrycie" ds --unadopt crm
check "zestaw działa dalej" grep -q running "$C/crm"
check "usunięcie zestawu przez --remove niemożliwe" fails ds --remove office --yes
check "nadal działa" grep -q running "$C/office"
}

test_access() { python3 -B "$TESTS/access_test.py" || FAILED=1; }

test_paneltunnel() {
export PANEL_CONF_DIR="$ROOT/panel" PANEL_CONTROL="$ROOT/restart-panel"
P=$((20000 + RANDOM % 9000)); mkdir -p "$PANEL_CONF_DIR"; echo "PANEL_PORT=$P" >"$PANEL_CONF_DIR/panel.env"
cat >"$PANEL_CONTROL" <<EOF
[[ ! -f "$ROOT/panel.pid" ]] || kill "\$(cat "$ROOT/panel.pid")" 2>/dev/null
unset PANEL_DOMAIN ACCESS_TEAM ACCESS_AUD ACCESS_EMAILS; set -a; source "$PANEL_CONF_DIR/panel.env"; set +a
[[ ! -f "$ROOT/stary-panel" ]] || PANEL_DOMAIN=
[[ ! -f "$ROOT/dziurawy" ]] || { echo 'import http.server,sys;http.server.test(http.server.SimpleHTTPRequestHandler,port=int(sys.argv[1]),bind="127.0.0.1")' >"$ROOT/d.py"; python3 -B "$ROOT/d.py" "$P" >/dev/null 2>&1 9>&- & echo \$! >"$ROOT/panel.pid"; exit 0; }
python3 -B "$TESTS/../panel/server.py" >/dev/null 2>&1 9>&- & echo \$! >"$ROOT/panel.pid"
EOF
trap 'kill $(cat "$ROOT/panel.pid") 2>/dev/null; rm -rf "$ROOT"' EXIT
AUD="$(printf 'a%.0s' $(seq 64))"
TT="$(printf '{"a":"%032d","t":"11111111-2222-3333-4444-555555555555","s":"x"}' 7 | base64 | tr -d '\n')"
pt() { local t=$1; shift; printf '%s' "$t" | bash "$DS" "$@" >"$OUT" 2>&1; }
opts=(--access-team zespol --access-aud "$AUD" --access-email ania@example.com --access-email jan@example.com)
R="$STUB_STATE/containers/dks-panel-tunnel"
check "bez listy adresów odrzucone" fails pt "$TT" --panel-tunnel panel.example.com --access-team zespol --access-aud "$AUD"
check "zły AUD odrzucony" fails pt "$TT" --panel-tunnel panel.example.com --access-team zespol --access-aud abc --access-email a@b.pl
check "zły token odrzucony" fails pt abc --panel-tunnel panel.example.com "${opts[@]}"
check "ustawienia nietknięte" test "$(cat "$PANEL_CONF_DIR/panel.env")" = "PANEL_PORT=$P"
touch "$ROOT/dziurawy"
check "panel bez ochrony nie dostaje tunelu" fails pt "$TT" --panel-tunnel panel.example.com "${opts[@]}"
check "tunel nie wystartował" fails test -e "$R"
rm "$ROOT/dziurawy"
check "tunel do panelu" pt "$TT" --panel-tunnel panel.example.com "${opts[@]}"
check "działa" test -e "$R"
check "podpowiedź trasy" grep -q "panel.example.com -> http://127.0.0.1:$P" "$OUT"
check "lista adresów zapisana" grep -qx 'ACCESS_EMAILS=ania@example.com,jan@example.com' "$PANEL_CONF_DIR/panel.env"
check "token tylko dla roota" test "$(ls -l "$PANEL_TUNNEL_DIR/.env" | cut -c1-10)" = "-rw-------"
check "bez publikowanych portów" fails grep -q 'ports:' "$PANEL_TUNNEL_DIR/compose.yaml"
check "token nie trafia do argumentów" fails grep -q "$TT" "$STUB_STATE/calls"
check "zmiana listy bez podawania tokenu" pt "" --panel-tunnel panel.example.com --access-team zespol --access-aud "$AUD" --access-email jan@example.com
check "nowa lista" grep -qx 'ACCESS_EMAILS=jan@example.com' "$PANEL_CONF_DIR/panel.env"
rm "$R"; ds --check; check "alert o tunelu" grep -q 'Tunel do panelu nie działa' "$OUT"
check "wyłączenie" ds --panel-tunnel off
check "ustawienia usunięte" test "$(cat "$PANEL_CONF_DIR/panel.env")" = "PANEL_PORT=$P"
check "token usunięty" fails test -e "$PANEL_TUNNEL_DIR"
}

test_users() {
check "pusta grupa" ds --docker-users
check "komunikat o pustej" grep -q 'jest pusta' "$OUT"
check "dodanie bez potwierdzenia odrzucone" fails ds --docker-user-add ania
check "dodanie" ds --docker-user-add ania --yes
check "ponowne dodanie" ds --docker-user-add ania --yes
check "bez duplikatu" test "$(cat "$STUB_STATE/group-docker")" = ania
ds --docker-user-add jan --yes; ds --docker-users --porcelain
check "lista kont i członków" test "$(tr '\t\n' '= ' <"$OUT")" = "ania=1 jan=1 "
check "usunięcie" ds --docker-user-remove ania
check "został tylko jan" test "$(cat "$STUB_STATE/group-docker")" = jan
check "usunięcie spoza grupy odrzucone" fails ds --docker-user-remove ania
check "nieistniejące konto odrzucone" fails ds --docker-user-add brak --yes
check "root odrzucony" fails ds --docker-user-add root --yes
check "zła nazwa odrzucona" fails ds --docker-user-add '-x' --yes
}

test_backup() {
D="$BASE_DIR/app"; B="$SERVICE_BACKUP_DIR/app"
/bin/cat >"$ROOT/hour" <<<0
ds -n app -i nginx -m subdomain -d app.example.com -p 80 --env A=stare
ds -n db -i postgres:16 -m internal; ds --link app:db
echo stare >"$D/data/plik"
: >"$STUB_STATE/calls"
check "kopia" ds --backup app
ID="$(ls "$B" | head -1)"; ID="${ID%.tar.gz}"
check "zatrzymanie i ponowny start" test "$(grep -Eo 'yaml (stop|start)' "$STUB_STATE/calls" | tr '\n' ' ')" = "yaml stop yaml start "
check "usługa działa" grep -q running "$STUB_STATE/containers/app"
check "kopia tylko dla roota" test "$(ls -ld "$B/$ID.tar.gz" | cut -c1-10)" = "-rw-------"
: >"$STUB_STATE/calls"
check "kopia --live" ds --backup app --live
check "bez zatrzymania" fails grep -q 'yaml stop' "$STUB_STATE/calls"
echo nowe >"$D/data/plik"; echo A=nowe >"$D/.env"; echo x >"$D/data/dodany"
check "przywracanie bez --yes odrzucone" fails ds --restore app --from "$ID"
check "zły identyfikator odrzucony" fails ds --restore app --from ../x --yes
check "przywrócenie" ds --restore app --from "$ID" --yes
check "dane wróciły" grep -q stare "$D/data/plik"
check "zmienne wróciły" grep -q A=stare "$D/.env"
check "nowy plik zniknął" fails test -e "$D/data/dodany"
check "powiązanie zostało" grep -q LINK=db "$D/.service.conf"
check "stan sprzed przywrócenia w kopii" tar -xzOf "$B/$(ls "$B" | tail -1)" app/data/dodany
echo wazne >"$D/data/plik"
touch "$STUB_STATE/fail-up"
check "nieudane przywrócenie" fails ds --restore app --from "$ID" --yes
check "obecne dane zostały" grep -q wazne "$D/data/plik"
rm "$STUB_STATE/fail-up"
check "bez śmieci po przywracaniu" test -z "$(find "$BASE_DIR" -maxdepth 1 -name '.restore*')"
check "usunięcie usługi" ds --remove app --yes
check "kopie zostały" test -f "$B/$ID.tar.gz"
check "przywrócenie usuniętej" ds --restore app --from "$ID"
check "usługa wdrożona" test -f "$HAPROXY_CONFD/app.cfg"
check "z danymi" grep -q stare "$D/data/plik"
check "bez starego powiązania" fails grep -q LINK= "$D/.service.conf"
ds --remove app --yes; touch "$STUB_STATE/fail-up"
check "nieudane odtworzenie usuniętej" fails ds --restore app --from "$ID"
check "bez pozostałości" fails test -e "$D"
rm "$STUB_STATE/fail-up"; ds --restore app --from "$ID"
export SERVICE_BACKUP_KEEP=2 SERVICE_BACKUP_REMOTE=kopie@host:/k
check "kopia wszystkich" ds --backup-all
check "limit kopii" test "$(ls "$B" | wc -l)" -eq 2
check "wysłanie na drugi serwer" grep -q 'rsync .*./db/.*kopie@host:/k/' "$STUB_STATE/calls"
touch "$STUB_STATE/fail-rsync"; ds --backup app; code=$?
check "nieudana wysyłka daje kod 6" test "$code" -eq 6
check "lista kopii" ds --backups
check "obie usługi na liście" test "$(cut -d' ' -f1 "$OUT" | sort -u | tr '\n' ' ')" = "app db "
}

cf_setup() {
export HAPROXY_RUNTIME=container HAPROXY_CERT_DIR="$ROOT/haproxy/certs" HAPROXY_TLS_CERT=/c/ CERTBOT_EMAIL=test@example.com
cp "$TESTS/../haproxy/haproxy.cfg" "$HAPROXY_CFG"
mkdir -p "$HAPROXY_CERT_DIR" "$STUB_STATE/containers" "$HAPROXY_COMPOSE_DIR"; echo running >"$STUB_STATE/containers/haproxy"
cp "$TESTS/../haproxy/compose.yaml" "$HAPROXY_COMPOSE_DIR/"
CF="$ROOT/cf.json"
python3 -B "$TESTS/fake_cloudflare.py" "$CF" "$ROOT/cf.port" & trap "kill $!; rm -rf '$ROOT'" EXIT
for _ in $(seq 100); do [[ -s "$ROOT/cf.port" ]] && break; /bin/sleep 0.1; done
export CLOUDFLARE_API="http://127.0.0.1:$(cat "$ROOT/cf.port")" CLOUDFLARE_TRACE_URL="http://127.0.0.1:$(cat "$ROOT/cf.port")/trace"
}

test_cloudflare() {
cf_setup

check "bez tokenu API nieużywane" ds -n app -i nginx -m subdomain -d app.example.com -p 80 --cloudflare
check "brak rekordów" fails grep -q app.example.com "$CF"
echo dobry-token >"$CLOUDFLARE_TOKEN_FILE"; chmod 644 "$CLOUDFLARE_TOKEN_FILE"
check "token czytelny dla innych odrzucony" fails ds -n app
chmod 600 "$CLOUDFLARE_TOKEN_FILE"
check "rekord A" ds -n app
check "adres serwera i proxy" grep -q '"A 203.0.113.9 app.example.com True docker-service"' "$CF"
cp "$CF" "$ROOT/cf.before"
check "ponowienie" ds -n app
check "bez duplikatu" cmp -s "$CF" "$ROOT/cf.before"
check "certyfikat przez DNS" ds -n app --tls
check "metoda dns-cloudflare" grep -q 'certbot/dns-cloudflare.*--dns-cloudflare-credentials' "$STUB_STATE/calls"
check "token nie trafia do argumentów" fails grep -q dobry-token "$STUB_STATE/calls"
check "plik certbota chroniony" test -z "$(find "$CERTBOT_CLOUDFLARE_INI" -perm +077 2>/dev/null || find "$CERTBOT_CLOUDFLARE_INI" -perm /077)"
check "zmiana domeny" ds -n app -d nowa.example.com
check "stary rekord usunięty" fails grep -q ' app.example.com' "$CF"
ds -n obca -i nginx -m subdomain -d zajeta.example.com -p 80 --cloudflare; code=$?
check "cudzy rekord daje kod 5" test "$code" -eq 5
check "cudzy rekord nietknięty" grep -q '"A 198.51.100.1 zajeta.example.com False "' "$CF"
check "usunięcie obcej" ds --remove obca --yes
check "cudzy rekord nadal jest" grep -q 'zajeta.example.com' "$CF"
check "domena spoza strefy przez webroot" ds -n inna -i nginx -m subdomain -d inna.test.org -p 80 --tls
check "metoda webroot" grep -q -- '--webroot -w /webroot -d inna.test.org' "$STUB_STATE/calls"

TT="$(printf '{"a":"%032d","t":"11111111-2222-3333-4444-555555555555","s":"x"}' 7 | base64 | tr -d '\n')"
stdin() { local text=$1; shift; printf '%s' "$text" | bash "$DS" "$@" >"$OUT" 2>&1; }
check "zły token API odrzucony" fails stdin zly-token-o-pelnej-dlugosci --cloudflare-token
check "poprzedni token został" grep -qx dobry-token "$CLOUDFLARE_TOKEN_FILE"
check "dobry token API" stdin dobry-token-o-pelnej-dlugosci --cloudflare-token
check "domeny tokenu" grep -q 'Domeny: example.com' "$OUT"
check "token w pliku tylko dla roota" test "$(ls -l "$CLOUDFLARE_TOKEN_FILE" | cut -c1-10)" = "-rw-------"
check "tunel bez tokenu odrzucony" fails ds --tunnel on
check "zły token tunelu odrzucony" fails stdin abc --tunnel-token
check "token tunelu" stdin "$TT" --tunnel-token
check "sam token nie włącza tunelu" fails test -e "$STUB_STATE/containers/cloudflared"
check "włączenie tunelu" ds --tunnel on
check "cloudflared działa" test -e "$STUB_STATE/containers/cloudflared"
check "DNS przełączony na tunel" grep -q '"CNAME .*cfargotunnel.com nowa.example.com' "$CF"
check "bez rekordu A" fails grep -q '"A .* nowa.example.com' "$CF"
check "wyłączenie tunelu" ds --tunnel off
check "DNS wraca na serwer" grep -q '"A 203.0.113.9 nowa.example.com' "$CF"
check "cloudflared zatrzymany" fails test -e "$STUB_STATE/containers/cloudflared"
check "HAProxy bez przerwy" fails grep -q 'up -d haproxy' "$STUB_STATE/calls"
check "ponowne włączenie" ds --tunnel on
check "usunięcie tokenu przy włączonym tunelu odrzucone" fails stdin "" --tunnel-token
check "tunel" ds -n app
check "CNAME do tunelu" grep -q '"CNAME 11111111-2222-3333-4444-555555555555.cfargotunnel.com nowa.example.com True docker-service"' "$CF"
check "trasa przed regułą końcową" grep -q '"cudza.example.com nowa.example.com \*"' "$CF"
check "usunięcie" ds --remove app --yes
check "rekord i trasa usunięte" fails grep -q nowa.example.com "$CF"
check "cudza trasa została" grep -q '"cudza.example.com \*"' "$CF"
echo zly-token >"$CLOUDFLARE_TOKEN_FILE"
ds -n app -i nginx -m subdomain -d app.example.com -p 80 --cloudflare; code=$?
check "zły token: usługa działa, kod 5" test "$code" -eq 5
}

test_panel() { panel_part services; }
test_operations() { panel_part operations; }
test_account() { panel_part account; }

panel_part() {
export HAPROXY_RUNTIME=container DOCKER_SERVICE_BIN="$DS" PANEL_CONF_DIR="$ROOT/panel"
cp "$TESTS/../haproxy/haproxy.cfg" "$HAPROXY_CFG"
mkdir -p "$STUB_STATE/containers" "$HAPROXY_COMPOSE_DIR"; echo running >"$STUB_STATE/containers/haproxy"
cp "$TESTS/../haproxy/compose.yaml" "$HAPROXY_COMPOSE_DIR/"
export HAPROXY_CERT_DIR="$ROOT/haproxy/certs" HAPROXY_TLS_CERT=/usr/local/etc/haproxy/certs/ CERTBOT_EMAIL=test@example.com
mkdir -p "$HAPROXY_CERT_DIR"
python3 -B "$TESTS/panel_test.py" "$1" || FAILED=1
}

"test_$2" || true
exit $FAILED
