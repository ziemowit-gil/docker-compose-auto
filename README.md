<img src="panel/static/logo.svg" alt="" width="72" height="72">

# dks: usługi Docker za HAProxy

Jednym poleceniem albo kilkoma kliknięciami uruchomisz na swoim serwerze stronę, bazę danych lub inną usługę w Dockerze. `dks` utworzy katalogi, sieć i plik Compose, dopisze domenę do HAProxy i pilnuje, żeby nieudana zmiana nie zepsuła tego, co już działa.

Pełna nazwa polecenia to `docker-service`. `dks` jest jej skrótem, oba działają tak samo.

![Lista usług w panelu](docs/screeny/uslugi.jpg)

> **Zanim użyjesz na produkcji:** testy sprawdzają skrypt na atrapach Dockera, HAProxy, Cloudflare i ufw. Wygenerowane pliki przeszły kontrolę składni prawdziwym HAProxy 2.8, nginx 1.24 i Docker Compose, ale całość nie działała jeszcze na serwerze. Pierwszą instalację zrób na serwerze testowym, według [listy kontrolnej](docs/test-na-serwerze.md).

## Instalacja krok po kroku

Potrzebujesz serwera z Linuksem (systemd), Dockera z Compose v2 i Pythona 3.8 lub nowszego.

**1. Skopiuj ten katalog na serwer i wejdź do niego.**

**2. Zainstaluj.** To polecenie uruchomi też HAProxy w kontenerze:

```bash
sudo ./install.sh --haproxy-container
```

Jeśli porty 80 i 443 są już zajęte, instalator to wykryje i niczego nie zmieni. Wybierz wtedy inny wariant:

| Co już działa na serwerze | Polecenie | Szczegóły |
|---|---|---|
| Nic na portach 80 i 443 | `sudo ./install.sh --haproxy-container` | |
| nginx | `sudo ./install.sh --nginx` | [Serwer z nginx](#serwer-z-nginx) |
| BigBlueButton (HAProxy i nginx) | `sudo ./install.sh --nginx` | [Serwer z BigBlueButton](#serwer-z-bigbluebutton) |
| Własny HAProxy na portach 80 i 443 | `sudo ./install.sh` | [HAProxy na hoście](#haproxy-na-hoście) |

**3. Otwórz panel.** Ze względów bezpieczeństwa działa tylko na samym serwerze, więc na swoim komputerze zestaw tunel SSH:

```bash
ssh -L 9180:127.0.0.1:9180 uzytkownik@serwer
```

Zostaw to okno otwarte i wejdź na http://127.0.0.1:9180.

**4. Załóż konto.** Panel poprosi o token. Odczytasz go na serwerze:

```bash
sudo cat /etc/docker-panel/token
```

![Zakładanie konta](docs/screeny/konto-start.jpg)

Po założeniu konta token przestaje działać, a Ty logujesz się swoim loginem i hasłem.

**5. Dodaj pierwszą usługę** przyciskiem „Nowa usługa” albo w terminalu:

```bash
sudo dks
```

Skrypt zapyta o wszystko po kolei.

## Panel

### Nowa usługa

![Formularz nowej usługi](docs/screeny/nowa-usluga.jpg)

| Pole | Co wpisać |
|---|---|
| Nazwa | Krótka nazwa z małych liter i cyfr, np. `blog`. |
| Obraz Docker | Nazwa obrazu z wersją, np. `ghost:5`. |
| Przez domenę | Dla stron i aplikacji WWW. Domena musi wskazywać na serwer. |
| Przez osobny port | Dla usług bez strony WWW, z którymi łączysz się spoza serwera. |
| Tylko wewnątrz | Dla baz danych. Usługa nie jest widoczna z zewnątrz ani dla innych grup. |
| Port w kontenerze | Port, na którym słucha aplikacja. Znajdziesz go w opisie obrazu. |
| Certyfikat HTTPS | Darmowy certyfikat Let's Encrypt, odnawiany automatycznie. |
| Domena działa przez Cloudflare | Zaznacz, jeśli przy domenie w Cloudflare świeci pomarańczowa chmurka albo używasz tunelu. |
| Konto Cloudflare | Pojawia się, gdy masz zapisane konta. „Automatycznie” dobiera konto po domenie. |
| Grupa sieci | Ta sama grupa dla usług, które mają się widzieć, np. sklepu i jego bazy. |
| Wolumeny | Miejsca, w których usługa trzyma dane. Jeśli ich nie znasz, zaznacz automatyczne tworzenie. |
| Zmienne środowiskowe | Ustawienia aplikacji, np. `POSTGRES_PASSWORD=...`. |

### Zestawy, które działały już wcześniej

Panel wykrywa kontenery uruchomione na serwerze bez `dks` i pokazuje je jako **Znalezione na serwerze**. Przycisk „Dodaj” umieszcza zestaw w panelu: zobaczysz jego stan, zużycie i logi, a także zatrzymasz go lub uruchomisz. Alerty obejmą go automatycznie.

`dks` niczego przy tym nie przenosi, nie zatrzymuje i nie odtwarza. Pliki Compose, dane, adresy i nazwy kontenerów zostają takie, jak były. „Ukryj” usuwa tylko wpis z panelu.

Takim zestawom `dks` nie robi kopii i ich nie aktualizuje, bo nie zna ich budowy. Rób to tak jak dotąd.

### Codzienne zadania

- **Otwórz WWW** otwiera stronę usługi w nowej karcie. Mają go tylko usługi z domeną.
- **Restart** uruchamia usługę ponownie, ale nie wczytuje nowych zmiennych. Robi to „Zapisz i zastosuj” w oknie **Zmienne**.
- **Wolumeny** dodają i odpinają katalogi z danymi. Odpięcie niczego nie kasuje.
- **Compose** pokazuje plik `compose.yaml` i pozwala zmienić całą listę wolumenów naraz.
- **Porty** zmieniają też dostęp: możesz odciąć bazę od świata, zaznaczając „Tylko wewnątrz”.
- **Limity** ograniczają pamięć i procesor, żeby jedna usługa nie zajęła całego serwera.
- **Usuń** wymaga wpisania nazwy usługi. Dane zostają na serwerze, chyba że zaznaczysz ich bezpowrotne usunięcie.

Rzadsze czynności są pod przyciskiem **Więcej**. Zmiana zmiennych, wolumenów, sieci lub portu odtwarza kontener, więc usługa przez chwilę nie odpowiada. Jeśli była zatrzymana, zostanie przy tym uruchomiona.

![Okno wolumenów](docs/screeny/wolumeny.jpg)

Przy każdej usłudze widać, ile zajmuje pamięci i procesora. Zanim ustawisz limit, popatrz na te liczby przy zwykłym ruchu i zostaw zapas: usługę, która przekroczy limit pamięci, system zabije.

![Okno limitów](docs/screeny/limity.jpg)

### Aktualizacje

![Okno aktualizacji](docs/screeny/aktualizacja.jpg)

**Aktualizuj** pobiera nowszą wersję obrazu. Gdy kontener nie utrzyma się przez kilka sekund, wróci poprzednia wersja. Możesz też wrócić do niej później jednym przyciskiem.

Powrót zmienia sam obraz, nie dane. Po dużej aktualizacji bazy starsza wersja może ich już nie odczytać, dlatego zostaw zaznaczone „Najpierw zrób kopię zapasową”. Między głównymi wersjami Postgresa (np. 16 i 17) dane trzeba przenieść osobno.

### Kopie zapasowe

![Kopie zapasowe](docs/screeny/kopie.jpg)

Kopia obejmuje wolumeny, zmienne i ustawienia usługi. Na czas jej robienia usługa się zatrzymuje, dzięki czemu pliki bazy są spójne. Zostaje 7 ostatnich kopii każdej usługi.

- **Przywracanie** cofa dane i zmienne, a domenę, porty i sieci zostawia bez zmian. Obecny stan najpierw trafia do nowej kopii.
- **Usunięta usługa** też ma swoje kopie. Przywrócenie stawia ją od nowa.

Codzienne kopie o 2:30 włączysz tak:

```bash
sudo systemctl enable --now docker-service-backup.timer
```

**Kopie na tym samym serwerze nie ochronią przed awarią dysku.** Żeby trafiały też na drugi, ustaw `SERVICE_BACKUP_REMOTE` w `/etc/docker-service.conf`, np. `kopie@backup.example.com:/kopie`. Konto root musi się tam logować kluczem SSH. Kopie zawierają hasła i nie są szyfrowane. Co jakiś czas sprawdź, czy da się z nich odtworzyć usługę.

### Sieci i powiązania

![Sieci i powiązania](docs/screeny/sieci.jpg)

Każda usługa dostaje własną podsieć. Żeby dwie usługi się widziały, umieść je w jednej grupie albo powiąż. Łączą się wtedy po nazwach: `sklep` znajdzie bazę pod adresem `sklep-db`.

**Bazy danych ustawiaj jako „Tylko wewnątrz”.** Usługi z domeną lub portem należą też do wspólnej sieci HAProxy i mogą się tam nawzajem widzieć, nawet z różnych grup. Usługa wewnętrzna do niej nie wchodzi, więc widzą ją tylko jej grupa i usługi, z którymi ją powiążesz.

### Porty

![Zajęte porty](docs/screeny/porty.jpg)

Widok pokazuje, co zajmuje porty na serwerze. Zmiana portu zewnętrznego odtwarza kontener HAProxy, więc **na chwilę znikają wszystkie usługi**.

### Rejestr obrazów

![Rejestr obrazów](docs/screeny/rejestr.jpg)

Własny magazyn obrazów Docker z hasłem i HTTPS. Wymaga HAProxy w kontenerze albo nginx i ustawionego `CERTBOT_EMAIL`. Podaj domenę, a panel pokaże gotowe polecenia do wysłania pierwszego obrazu. Tej domeny nie prowadź przez proxy Cloudflare, bo ogranicza ono rozmiar wysyłanych plików.

### Cloudflare

![Ustawienia Cloudflare](docs/screeny/cloudflare.jpg)

Tu dodasz konta Cloudflare, włączysz tunel i wybierzesz usługi, które idą przez Cloudflare. Zapisanych tokenów panel już nie pokaże. Szczegóły są w rozdziale [Cloudflare](#cloudflare-1).

### Alerty

![Ustawienia alertów](docs/screeny/alerty.jpg)

Ustaw komunikator (ntfy, Slack, Discord albo własny webhook) lub e-mail, a potem wyślij wiadomość próbną. Serwer co 2 minuty sprawdza usługi i napisze, gdy:

- usługa przestanie działać, zacznie się sama restartować albo jej test stanu zgłosi błąd,
- nie działa HAProxy lub tunel Cloudflare,
- certyfikat wygasa w ciągu 10 dni,
- dysk jest zajęty w co najmniej 90%,
- nie uda się nocna kopia zapasowa.

Dostaniesz też wiadomość, gdy problem minie. Usługa zatrzymana przez Ciebie nie wywołuje alertu.

**Serwer nie powiadomi o własnej awarii.** Gdy wyłączy się cały albo straci internet, nie ma kto wysłać wiadomości. Dodaj zewnętrzne sprawdzanie strony, np. w Uptime Kuma na innym serwerze.

### Dostęp do Dockera

![Dostęp do Dockera](docs/screeny/dostep.jpg)

Lista kont serwera, które mogą używać Dockera bez `sudo`. **Taki dostęp daje w praktyce uprawnienia roota**, więc przyznawaj go tylko zaufanym osobom. Zmiana działa po ponownym zalogowaniu. To nie są konta do panelu: panel ma jedno konto.

### Logowanie dwuskładnikowe

![Włączanie logowania dwuskładnikowego](docs/screeny/2fa.jpg)

W widoku **Konto** zeskanuj kod aplikacją, np. Google Authenticator lub 1Password. Zapisz kody zapasowe: przydadzą się, gdy zgubisz telefon.

Nie możesz się zalogować? Na serwerze wyłączysz 2FA:

```bash
sudo docker-panel --reset-2fa
```

Zapomniane hasło wymaga założenia konta od nowa. Usługi zostają bez zmian:

```bash
sudo docker-panel --reset-account
```

### Panel przez tunel Cloudflare (opcjonalnie)

Domyślnie do panelu wchodzisz przez SSH. Jeśli wolisz zwykły adres, np. `https://panel.example.com`, włącz osobny tunel Cloudflare. Serwer nie otwiera wtedy żadnego portu, a przed panelem stoi logowanie Cloudflare Access, dopiero za nim konto i 2FA.

**1. W Cloudflare utwórz aplikację Access, zanim powstanie tunel.** Zero Trust → Access controls → Applications → „Create new application” → „Self-hosted and private”. Podaj adres panelu i dodaj regułę „Allow” dla konkretnych adresów e-mail. Skopiuj „Application Audience (AUD) Tag” z dodatkowych ustawień aplikacji.

**2. Utwórz osobny tunel** (Networking → Tunnels) i skopiuj jego token.

**3. Na serwerze uruchom polecenie.** Zapyta o token tunelu i nie pokaże go na ekranie:

```bash
sudo dks --panel-tunnel panel.example.com --access-team NAZWA-ZESPOLU --access-aud AUD --access-email ania@example.com --access-email jan@example.com
```

`NAZWA-ZESPOLU` to początek adresu `….cloudflareaccess.com`.

**4. Dodaj trasę tunelu** („Published application”): adres panelu z usługą `http://127.0.0.1:9180`. Z [tokenem API](#token-api) `dks` zrobi to sam.

Panel sam sprawdza podpis Cloudflare Access i listę adresów. Jeśli reguły w Cloudflare zostaną źle ustawione albo usunięte, nikt nie zobaczy nawet ekranu logowania. `dks` nie włączy też tunelu, dopóki panel nie odmówi wejścia bez Access. Wejście przez SSH działa nadal, na wypadek awarii.

Żeby zmienić listę osób, podaj polecenie jeszcze raz z pełną listą; zapisany token zostaje. Wyłączenie:

```bash
sudo dks --panel-tunnel off
```

## Terminal

Strona pod domeną, z certyfikatem:

```bash
sudo dks --name blog --image ghost:5 --domain blog.example.com --mode subdomain --port 2368 --auto-volumes --tls
```

Baza danych na osobnym porcie. Hasło jest w pliku, żeby nie trafiło do historii poleceń:

```bash
sudo dks --name db --image postgres:16 --mode port --external-port 5432 --port 5432 --volume pg:/var/lib/postgresql/data --env-file ./db.env
```

Aktualizacja: podaj nazwę i to, co chcesz zmienić. Reszta zostaje.

```bash
sudo dks --name blog --image ghost:6
```

Baza dostępna tylko dla sklepu, bez portu na świat:

```bash
sudo dks --name sklep-db --image postgres:16 --mode internal --group sklep --auto-volumes --env-file ./db.env
```

Nowsza wersja z kopią zapasową, a w razie kłopotów powrót:

```bash
sudo dks --update blog --backup-first
```

```bash
sudo dks --rollback blog
```

Usunięcie razem z danymi (dodaj `--keep-data`, żeby je zostawić):

```bash
sudo dks --remove blog
```

Do wnętrza kontenera wejdziesz aliasem o nazwie usługi, np. `blog`, po ponownym zalogowaniu na serwer. Jeśli taka nazwa jest już zajęta przez polecenie systemowe, alias nazywa się `blog-sh`. Potrzebna jest przynależność do grupy `docker`.

### Najważniejsze opcje

| Opcja | Co robi |
|---|---|
| `--name`, `--image` | Nazwa usługi i obraz. |
| `--mode subdomain` + `--domain` | Usługa pod domeną. |
| `--mode port` + `--external-port` | Usługa na osobnym porcie. |
| `--mode internal` | Usługa bez dostępu z zewnątrz. |
| `--port` | Port aplikacji w kontenerze. |
| `--env`, `--env-file` | Zmienne, pojedynczo lub z pliku. |
| `--volume nazwa:/sciezka` | Katalog na dane w `/opt/<usługa>/<nazwa>`. Zastępuje całą listę. Bez żadnego powstaje `data:/data`. |
| `--auto-volumes` | Tworzy wolumeny, które deklaruje obraz. |
| `--add-volume`, `--detach-volume` | Dodaje lub odpina wolumen istniejącej usługi. |
| `--volume-owner 472:472` | Właściciel katalogów, gdy aplikacja nie działa jako root (np. Grafana). |
| `--memory 512m`, `--cpus 1.5` | Limity pamięci i procesora. `0` je usuwa. |
| `--group sklep` | Wspólna sieć dla kilku usług. |
| `--subnet 10.50.1.0/24` | Własna podsieć nowej grupy. |
| `--link A:B`, `--unlink A:B` | Łączy lub rozłącza dwie usługi. |
| `--tls` | Certyfikat HTTPS. |
| `--cloudflare` | Obsługa ruchu przez Cloudflare. |
| `--cf-account NAZWA` | Konto Cloudflare usługi. `auto` dobiera je po domenie. |
| `--alias`, `--no-alias` | Inna nazwa aliasu albo jego brak. |

### Pozostałe polecenia

| Polecenie | Co robi |
|---|---|
| `dks --list` | Lista usług i ich stan. |
| `dks --start`, `--stop`, `--restart NAZWA` | Sterowanie usługą. |
| `dks --ports`, `--networks`, `--links` | Zajęte porty, sieci, powiązania. |
| `dks --discover` | Zestawy i kontenery, które działają poza `dks`. |
| `dks --adopt NAZWA --url ADRES` | Dodaje taki zestaw do panelu. `--unadopt` go ukrywa. |
| `dks --update NAZWA` | Aktualizuje obraz. Opcje: `--image`, `--backup-first`. |
| `dks --rollback NAZWA` | Wraca do poprzedniej wersji obrazu. |
| `dks --backup NAZWA`, `--backup-all` | Robi kopię. `--live` nie zatrzymuje usługi, ale kopia bazy może być niespójna. |
| `dks --backups` | Lista kopii. |
| `dks --restore NAZWA --from ID` | Przywraca dane z kopii. |
| `dks --check` | Sprawdza usługi, certyfikaty i dysk. |
| `dks --notify-test` | Wysyła próbny alert. |
| `dks --docker-users` | Kto ma dostęp do Dockera. Zmiany: `--docker-user-add`, `--docker-user-remove`. |
| `dks --cloudflare-accounts` | Konta Cloudflare i ich domeny. |
| `dks --tunnel on`, `off` | Włącza lub wyłącza tunel Cloudflare. |
| `dks --setup-haproxy-certs` | Podpina certyfikaty `dks` w HAProxy stojącym przed nginx. |
| `dks --panel-tunnel DOMENA` | Wejście do panelu przez tunel Cloudflare. `off` je wyłącza. |
| `dks --registry DOMENA` | Uruchamia rejestr obrazów. |
| `dks --registry-gc` | Zwalnia miejsce po usuniętych obrazach. |
| `dks --renew-certs` | Odnawia certyfikaty (normalnie robi to timer). |

Wszystkie opcje wypisze `dks --help`.

Kody wyjścia: `0` wszystko działa, `1` nic nie zmieniono albo zmiany cofnięto, `3` kontener nie działa stabilnie, `4` brak certyfikatu, `5` nie ustawiono Cloudflare, `6` kopia nie trafiła na drugi serwer. Przy kodach od `3` do `5` usługa jest już skonfigurowana.

## HTTPS

Wpisz swój adres e-mail jako `CERTBOT_EMAIL` w `/etc/docker-service.conf`. Oznacza to zgodę na [regulamin Let's Encrypt](https://letsencrypt.org/repository/). Domena musi wskazywać na serwer, a port 80 musi być otwarty.

```bash
sudo dks --name blog --tls
```

Masz własny certyfikat? Zapisz go razem z kluczem jako `/etc/haproxy/certs/<domena>.pem` i uruchom ponownie `sudo dks --name <usługa>`:

```bash
sudo install -m 640 -g 99 example.com.pem /etc/haproxy/certs/blog.example.com.pem
```

## Cloudflare

Opcja `--cloudflare` przekazuje aplikacji prawdziwy adres IP odwiedzającego. HAProxy wierzy tej informacji tylko wtedy, gdy przychodzi z adresów z `/etc/haproxy/cloudflare-ips.lst`. Porównuj tę listę co jakiś czas z https://www.cloudflare.com/ips/.

Oba tokeny wkleisz w panelu, w widoku **Cloudflare**. Są opcjonalne.

### Tunel, czyli bez otwartych portów 80 i 443

1. W Cloudflare utwórz tunel i skopiuj jego token.
2. Wklej go w panelu, zapisz i kliknij „Włącz tunel”.
3. Włącz Cloudflare przy usługach, które mają iść tunelem.
4. Bez tokenu API dodaj jeszcze w ustawieniach tunelu każdą domenę z adresem usługi `http://haproxy:80`.

Tunel wymaga HAProxy w kontenerze. Certyfikat z `--tls` nie jest wtedy potrzebny.

### Token API

Z tokenem `dks` sam doda i usunie rekord DNS lub trasę tunelu, a certyfikat dostaniesz bez otwartego portu 80.

W Cloudflare utwórz token z uprawnieniem **Zone: DNS: Edit** tylko dla swojej domeny. Do tuneli dodaj **Account: Cloudflare Tunnel: Edit**. Panel sprawdzi token, zanim go zapisze.

`dks` nie rusza rekordów, których sam nie utworzył. Jeśli domena ma już inny rekord, zobaczysz komunikat.

### Kilka kont Cloudflare

Domeny na różnych kontach? Zapisz token każdego z nich pod krótką nazwą, w widoku **Cloudflare** albo w terminalu:

```bash
sudo dks --cloudflare-token --cf-account fundacja
```

Wklej token, a potem naciśnij Enter i Ctrl+D. Przy tworzeniu usługi `dks` dobierze konto po domenie. Możesz też wybrać je samodzielnie, na liście w panelu lub opcją:

```bash
sudo dks --name blog --image ghost:5 --mode subdomain --domain blog.example.com --port 2368 --cloudflare --cf-account fundacja
```

Jeśli wybrane konto nie ma tej domeny, `dks` odmówi, zanim cokolwiek zmieni. Konta i ich domeny pokaże `sudo dks --cloudflare-accounts`. Konta, z którego korzysta jakaś usługa, nie da się usunąć.

Tunel należy zawsze do jednego konta, więc przez tunel pójdą tylko domeny z tego samego konta.

### Globalny klucz API

`dks` przyjmie też globalny klucz API, ale najpierw ostrzeże i poprosi o potwierdzenie oraz e-mail konta. **Taki klucz daje władzę nad całym kontem Cloudflare**: wszystkimi domenami, pocztą i płatnościami. Kto przejmie serwer, przejmie też konto. Wybierz osobny token, jeśli tylko możesz.

## Zapora (Ubuntu i Debian)

Porty otwierane przez Dockera omijają zwykłe reguły ufw. Ten skrypt to uwzględnia: zostawia SSH, 80 i 443 oraz porty, które wymienisz.

```bash
sudo docker-service-firewall --allow 5432@203.0.113.7/32
```

`5432@203.0.113.7/32` wpuszcza do bazy tylko jeden adres. Dla telefonii lub gier podaj UDP i zakres, np. `--allow 10000:10059/udp`.

Jeśli kontener ma dziś publiczny port, którego nie ma na liście, skrypt niczego nie zmieni i pokaże, co dopisać. Świadomą blokadę takich portów włącza `--block-published`. Istniejąca reguła SSH, np. ostrzejsze `limit`, zostaje bez zmian.
 Przy tunelu Cloudflare dodaj `--tunnel`, a 80 i 443 zostaną zamknięte. Za każdym razem podawaj pełną listę portów, bo zastępuje ona poprzednią.

Skrypt nie włącza zapory. Najpierw sprawdź, czy na liście jest Twój port SSH:

```bash
sudo ufw show added
```

Potem włącz ją, zostawiając otwarte drugie połączenie SSH na wypadek pomyłki:

```bash
sudo ufw enable
```

## Serwer z nginx

Gdy na serwerze działa już nginx, `dks` nie stawia własnego HAProxy, tylko dopisuje swoje strony do nginx:

- Każda usługa z domeną dostaje plik `/etc/nginx/conf.d/docker-service-<nazwa>.conf`. Twoich plików `dks` nie zmienia.
- Przed zmianą sprawdza konfigurację (`nginx -t`) i tylko ją przeładowuje, więc pozostałe strony działają bez przerwy. Po błędzie wraca poprzednia wersja.
- Nie doda domeny, która jest już w konfiguracji nginx, i wskaże plik, w którym ją znalazł.
- `--tls` działa od razu: nginx dostaje certyfikat Let's Encrypt, a timer go odnawia. Istniejących certyfikatów i certbota na serwerze nie rusza.
- Usługi nie mają wspólnej sieci, więc grupy są od siebie naprawdę oddzielone.
- W trybie `port` nginx nie pośredniczy: port otwiera bezpośrednio Docker, z pominięciem ufw. Użyj [zapory](#zapora-ubuntu-i-debian) z tego projektu albo trybu „Tylko wewnątrz”.
- Tunel Cloudflare i jego obsługa w panelu wymagają HAProxy w kontenerze.

### Serwer z BigBlueButton

BigBlueButton trzyma port 443 przez HAProxy, które oddaje strony do nginx. `install.sh --nginx` rozpoznaje taki układ i sam zapisuje potrzebne ustawienie.

Żeby działało `--tls`, podepnij raz certyfikaty `dks` w HAProxy:

```bash
sudo dks --setup-haproxy-certs
```

Polecenie dopisuje jeden katalog do linii `bind` z portem 443, sprawdza konfigurację i przeładowuje HAProxy bez zrywania połączeń. Domyślny certyfikat się nie zmienia, a przy błędzie wraca poprzedni plik.

Aktualizacja BigBlueButton może tę zmianę nadpisać i strony z `dks` pokażą wtedy ostrzeżenie. Jeśli masz włączone [alerty](#alerty), dostaniesz wiadomość; wystarczy ponowić powyższe polecenie. Pierwszą zmianę zrób poza godzinami spotkań.

## HAProxy na hoście

- Przy pierwszej usłudze skrypt dopisuje `/etc/haproxy/conf.d` do ustawień systemd i raz restartuje HAProxy. Później tylko przeładowuje konfigurację.
- Jeśli HAProxy ma już frontend na porcie 80, wpisz jego nazwę jako `HAPROXY_FRONTEND` w `/etc/docker-service.conf`.
- Frontend musi działać w trybie `http`. W trybie `tcp` HAProxy nie widzi domen, więc `dks` odmówi zmiany.
- Własny certyfikat wskaż w `HAPROXY_TLS_CERT`. Opcja `--tls`, rejestr i tunel wymagają HAProxy w kontenerze (`--tls` i rejestr działają też z nginx).
- Na systemach z SELinux może być potrzebne `setsebool -P haproxy_connect_any 1`.

## Ustawienia

Są w `/etc/docker-service.conf`. Najczęściej zmieniane:

| Ustawienie | Kiedy zmienić |
|---|---|
| `CERTBOT_EMAIL` | Chcesz używać `--tls`. |
| `SUBNET_POOL` | Podsieci `10.210.x.x` kolidują z VPN lub siecią firmową. |
| `SERVICE_BACKUP_REMOTE` | Kopie mają trafiać też na drugi serwer. |
| `SERVICE_BACKUP_KEEP` | Ile kopii każdej usługi zostawić (domyślnie 7). |
| `DISK_ALERT_PERCENT`, `CERT_ALERT_DAYS` | Progi alertów (domyślnie 90% i 10 dni). |
| `CLOUDFLARE_ORIGIN_IP` | Serwer źle rozpoznaje swój publiczny adres IP. |
| `HAPROXY_CFG`, `HAPROXY_CONFD` | HAProxy trzyma pliki w innym miejscu. |
| `ALIAS_SCOPE=user` | Alias ma mieć tylko osoba, która uruchamia `sudo`. |

## Gdy coś nie działa

| Objaw | Co zrobić |
|---|---|
| „Kontener nie działa stabilnie” | Zajrzyj do logów. Zwykle brakuje zmiennej, np. hasła do bazy. |
| „Port 80 zajmuje już inny program” | Zajrzyj do tabeli wariantów w [instalacji](#instalacja-krok-po-kroku). |
| Strona zwraca 503 lub 502 | Sprawdź port aplikacji w kontenerze. |
| Aplikacja nie może zapisywać plików | Ustaw `--volume-owner` na użytkownika z opisu obrazu. |
| Po dodaniu wolumenu zniknęły pliki aplikacji | Pusty katalog zasłonił pliki z obrazu. Odepnij go. |
| Nie działa HAProxy | `sudo docker logs haproxy` |
| Nie działa panel | `sudo journalctl -u docker-panel` |

Poprzednie wersje konfiguracji HAProxy są w `/var/backups/docker-service/` (ostatnie 20), a poprzednie zmienne usługi w `/opt/<nazwa>/.env.bak`. Kopie danych robisz osobno: [Kopie zapasowe](#kopie-zapasowe).

## Dostępność panelu

Panel projektowano zgodnie z WCAG 2.1 AA: działa z klawiatury, w obu motywach ma wystarczający kontrast i mieści się na ekranie o szerokości 320 px. Nie sprawdzano go jeszcze z czytnikiem ekranu. Sesja wygasa po 8 godzinach bez ostrzeżenia.

## Odinstalowanie

Najpierw usuń usługi przez `sudo dks --remove NAZWA`. Potem:

```bash
sudo dks --panel-tunnel off
```

```bash
sudo docker-service-firewall --remove
```

```bash
sudo systemctl disable --now docker-panel docker-service-renew.timer docker-service-backup.timer docker-service-check.timer
```

```bash
(cd /opt/haproxy && sudo docker compose --profile tunnel down)
```

```bash
sudo rm -rf /usr/local/lib/docker-panel /usr/local/lib/docker-service /etc/docker-panel /etc/docker-service.conf /etc/docker-service-cloudflare.token /etc/docker-service-cloudflare.d /etc/docker-service-stacks.d /usr/local/sbin/docker-service /usr/local/sbin/dks /usr/local/sbin/docker-panel /usr/local/sbin/docker-service-firewall /etc/systemd/system/docker-panel.service /etc/systemd/system/docker-service-renew.service /etc/systemd/system/docker-service-renew.timer /etc/systemd/system/docker-service-backup.service /etc/systemd/system/docker-service-backup.timer /etc/systemd/system/docker-service-check.service /etc/systemd/system/docker-service-check.timer /etc/docker-service-notify.json
```

Katalogi `/opt/haproxy`, `/etc/haproxy`, `/var/lib/docker-service` (certyfikaty) i `/var/backups/docker-service-data` (kopie danych) usuń ręcznie, jeśli nie są już potrzebne.

## Dla osób rozwijających projekt

Testy, bez Dockera i uprawnień roota:

```bash
bash tests/run.sh
```

Panel na danych pokazowych, pod http://127.0.0.1:9180. Token wypisze się w terminalu. Dane zostają między uruchomieniami; `--fresh` zaczyna od zera:

```bash
bash tests/demo.sh
```

## Licencja

[GPL-3.0](LICENSE). Możesz używać, zmieniać i rozpowszechniać ten kod. Jeśli rozpowszechniasz zmienioną wersję, udostępnij jej kod źródłowy na tej samej licencji. Program jest udostępniany bez żadnej gwarancji.
