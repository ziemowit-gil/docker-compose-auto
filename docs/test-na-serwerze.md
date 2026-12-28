# Test na prawdziwym serwerze

Dotychczasowe testy używały atrap. Ta lista sprawdza to, czego atrapy nie pokażą: prawdziwego Dockera, HAProxy, certyfikaty, zaporę i restart serwera. Zajmie około godziny.

**Potrzebujesz:** czystego serwera testowego z Ubuntu lub Debianem, Dockera z Compose v2 i Pythona 3.8+. Do kroku 11 także domeny wskazującej na ten serwer. Jeśli możesz, zrób najpierw migawkę maszyny.

**Gdy krok się nie uda,** zatrzymaj się i zapisz: numer kroku, pełny wynik polecenia oraz `sudo docker logs haproxy --tail 50`. Usuń z nich hasła i tokeny, zanim komuś je wyślesz.

Zamień `test.example.com` na swoją domenę. W krokach 1-10 domena nie musi jeszcze działać.

## 1. Instalacja

```bash
sudo ./install.sh --haproxy-container
```

```bash
sudo docker ps --format '{{.Names}}: {{.Status}}'
```

- [ ] `haproxy` ma po chwili status `healthy`, a `haproxy-acme` status `Up`.
- [ ] `systemctl is-active docker-panel` zwraca `active`.

## 2. Panel

Na swoim komputerze zestaw tunel i otwórz http://127.0.0.1:9180:

```bash
ssh -L 9180:127.0.0.1:9180 uzytkownik@serwer
```

- [ ] Token z `sudo cat /etc/docker-panel/token` pozwala założyć konto, a plik potem znika.
- [ ] Z innego komputera, bez tunelu, port 9180 serwera nie odpowiada.

## 3. Strona

```bash
sudo dks --name test-www --image nginx:1.27-alpine --mode subdomain --domain test.example.com --port 80 --volume dane:/dane
```

```bash
curl -s -H 'Host: test.example.com' http://127.0.0.1/ | grep title
```

- [ ] Widać `Welcome to nginx!`. Jeśli jest 503, odczekaj 10 sekund i ponów.
- [ ] Ponowne uruchomienie pierwszego polecenia kończy się bez błędu, a `sudo docker ps` pokazuje, że kontener nie wystartował od nowa.
- [ ] Po ponownym zalogowaniu alias `test-www` otwiera powłokę w kontenerze (dla konta z grupy `docker`).

## 4. Ochrona przed złą konfiguracją

```bash
echo 'to nie jest konfiguracja' | sudo tee /etc/haproxy/conf.d/zzz-test.cfg
```

```bash
sudo dks --name test-www --port 81
```

- [ ] Skrypt odmawia zmiany i mówi o błędzie w obecnej konfiguracji HAProxy.
- [ ] Strona z kroku 3 nadal odpowiada.

Posprzątaj, zanim pójdziesz dalej:

```bash
sudo rm /etc/haproxy/conf.d/zzz-test.cfg
```

## 5. Baza tylko wewnątrz

```bash
echo "POSTGRES_PASSWORD=$(openssl rand -hex 16)" > test-db.env
```

```bash
sudo dks --name test-db --image postgres:16 --mode internal --auto-volumes --env-file ./test-db.env
```

```bash
sudo docker exec test-www getent hosts test-db
```

- [ ] Ostatnie polecenie nic nie wypisuje: strona nie widzi bazy.

```bash
sudo dks --link test-www:test-db
```

- [ ] Po powiązaniu to samo polecenie `getent` pokazuje adres bazy.
- [ ] Katalog `/opt/test-db/data` zawiera pliki Postgresa.

## 6. Kopia i przywracanie

To najważniejszy krok. Zapisz coś w bazie i zrób kopię:

```bash
sudo docker exec test-db psql -U postgres -c "create table proba as select 'dane z kopii' as tekst"
```

```bash
sudo dks --backup test-db
```

Zepsuj dane i przywróć je. Identyfikator kopii pokaże `sudo dks --backups`:

```bash
sudo docker exec test-db psql -U postgres -c "drop table proba"
```

```bash
sudo dks --restore test-db --from IDENTYFIKATOR
```

```bash
sudo docker exec test-db psql -U postgres -c "select * from proba"
```

- [ ] Widać `dane z kopii`. Jeśli baza jeszcze wstaje, ponów po kilku sekundach.
- [ ] `sudo dks --remove test-db`, a potem to samo `--restore` odtwarza usługę razem z danymi. Powiązanie z kroku 5 trzeba dodać ponownie.

## 7. Aktualizacja i powrót

```bash
sudo dks --update test-www --image nginx:1.28-alpine --backup-first
```

```bash
sudo docker exec test-www nginx -v
```

- [ ] Wersja to 1.28.
- [ ] Po `sudo dks --rollback test-www` wersja to znów 1.27.
- [ ] `sudo dks --update test-www --image nginx:nie-ma-takiej` kończy się błędem, a strona działa dalej.

## 8. Limity

```bash
sudo dks --name test-www --memory 128m --cpus 0.5
```

```bash
sudo docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}}' test-www
```

- [ ] Wynik to `134217728 500000000`.
- [ ] Panel pokazuje zużycie pamięci i procesora oraz pamięć i dysk serwera.

## 9. Alerty

W panelu, w widoku **Alerty**, ustaw komunikator lub e-mail i wyślij wiadomość próbną. Potem wywołaj awarię:

```bash
sudo docker kill test-www
```

- [ ] Wiadomość próbna dotarła.
- [ ] W ciągu około 3 minut przychodzi alert o `test-www`.
- [ ] Po `sudo dks --start test-www` przychodzi wiadomość, że jest już w porządku.
- [ ] `sudo dks --stop test-www` nie wywołuje alertu. Uruchom potem usługę ponownie.

## 10. Osobny port i zapora

Trzymaj otwartą drugą sesję SSH.

```bash
sudo dks --name test-port --image nginx:1.27-alpine --mode port --external-port 18080 --port 80
```

Ze swojego komputera, nie z serwera:

```bash
curl -sI http://ADRES-SERWERA:18080 | head -1
```

- [ ] Odpowiada `200 OK`.

```bash
sudo docker-service-firewall
```

```bash
sudo ufw show added
```

- [ ] Na liście jest Twój port SSH. **Bez tego nie włączaj zapory.**

```bash
sudo ufw enable
```

- [ ] Nowa sesja SSH działa.
- [ ] Port 18080 ze swojego komputera przestał odpowiadać, a port 80 odpowiada.
- [ ] Po `sudo docker-service-firewall --allow 18080` znów odpowiada.
- [ ] Usługi nadal mają internet: `sudo docker exec test-www wget -qO- https://example.com | head -1`.

## 11. Certyfikat

Domena musi wskazywać na serwer. Wpisz `CERTBOT_EMAIL` w `/etc/docker-service.conf`, a potem:

```bash
sudo dks --name test-www --tls
```

- [ ] `https://test.example.com` otwiera się bez ostrzeżenia, a `http://` przekierowuje na `https://`.
- [ ] `sudo dks --renew-certs` kończy się bez błędu.

Let's Encrypt ogranicza liczbę nieudanych prób. Po błędzie najpierw sprawdź DNS i port 80.

## 12. Cloudflare (jeśli używasz)

- [ ] Token API zapisuje się w panelu, a po włączeniu Cloudflare przy `test-www` w DNS pojawia się rekord z komentarzem `docker-service`.
- [ ] Po włączeniu tunelu strona działa także po `sudo docker-service-firewall --tunnel`.
- [ ] Logi strony (`sudo docker logs test-www`) pokazują na końcu wiersza Twój publiczny adres IP.
- [ ] Usunięcie usługi usuwa też jej rekord DNS.

## 13. Restart serwera

```bash
sudo reboot
```

- [ ] Po kilku minutach strona, baza, panel i zapora działają bez Twojej pomocy.
- [ ] `systemctl list-timers 'docker-service*'` pokazuje sprawdzanie i odnawianie certyfikatów.

## 14. Sprzątanie

```bash
sudo dks --remove test-www
```

```bash
sudo dks --remove test-port
```

```bash
sudo dks --remove test-db
```

- [ ] `sudo dks --list` jest puste, a `sudo docker network ls` nie pokazuje sieci `grp_test-…` ani `lnk_…`.
- [ ] Kopie testowe usuń ręcznie z `/var/backups/docker-service-data/`, razem z plikiem `test-db.env`.

Jeśli wszystko jest odhaczone, możesz usunąć z README ostrzeżenie o testach na atrapach.
