---
id: "1"
title: "Start z PostgreSQL i architektura logiczna"
difficulty: "beginner"
section: "01-podstawy"
---

# 1. Start z PostgreSQL i architektura logiczna

## Informacje o module
- **Poziom trudności:** beginner
- **Cele nauki:** uruchomić PostgreSQL w **Podman** z trwałym wolumenem, poznać podstawowe polecenia **`psql`** oraz rozumieć hierarchię: klaster → baza → schemat → tabela.

W poprzednim module pisaliśmy zapytania, ale nie było jeszcze czego pytać. Teraz uruchomisz własny serwer PostgreSQL, połączysz się z nim i wczytasz dane. Najpierw jednak potrzebne jest kilka nazw: gdy komunikat o błędzie mówi, że „baza nie istnieje” albo „relacja nie istnieje”, musisz wiedzieć, na którym poziomie czegoś brakuje.

Baza postawiona „byle działała” mści się w przewidywalny sposób. Kontener bez wolumenu traci dane przy usunięciu, port otwarty na wszystkich adresach wystawia bazę z hasłem `dev` każdemu w tej samej sieci, a po tygodniu nie wiadomo, w której bazie i w którym schemacie leżą tabele. Dlatego tutaj każdą z tych rzeczy ustawiasz świadomie. Poznasz cztery poziomy, na których PostgreSQL trzyma obiekty, uruchomisz serwer w kontenerze, wczytasz dane, na których pracuje cały tutorial, i nauczysz się kilku poleceń klienta `psql`, którymi sprawdza się, co jest w bazie. Na końcu zobaczysz, skąd baza wie, o którą tabelę chodzi, gdy nie podasz schematu.

## 1. Jak to działa: hierarchia logiczna PostgreSQL

PostgreSQL porządkuje wszystko w czterech poziomach, z których każdy zawiera następny. Serwer przechowuje wiele baz, baza wiele schematów, a schemat wiele tabel:

- **Klaster (instancja serwera):** jeden uruchomiony serwer z własnym katalogiem danych, nasłuchujący na porcie (domyślnie `5432`). „Klaster” oznacza tu zbiór baz obsługiwanych przez jeden serwer, a nie grupę maszyn. Główny proces `postgres` uruchamia osobny proces dla każdego połączenia, dlatego setki połączeń kosztują zauważalnie więcej pamięci niż setki gorutyn.
- **Baza danych (`database`):** izolowana logicznie przestrzeń (połączenie dotyczy jednej bazy, więc `JOIN` między bazami nie zadziała).
- **Schemat (`schema`):** przestrzeń nazw *wewnątrz* bazy (domyślnie `public`). Porządkuje domeny i uprawnienia w większych aplikacjach, np. `sip` (rozkłady), `audit` (historia zmian), `staging` (surowy import GTFS, czyli popularnego formatu plików z rozkładami jazdy).
- **Tabela / widok / indeks / funkcja:** właściwe obiekty danych. **Widok** to zapisane pod nazwą zapytanie, którego używasz jak tabeli.

Kiedy użyć osobnej bazy, a kiedy osobnego schematu? Bazy są od siebie odcięte, więc nadają się dla rzeczy, które nie mają ze sobą nic wspólnego, np. dwóch różnych aplikacji. Schematy w jednej bazie można łączyć w jednym zapytaniu, więc nadają się do porządkowania części tej samej aplikacji. W dokumentacji i komunikatach błędów spotkasz też słowo **relacja** (*relation*): obejmuje ono tabele, widoki i inne obiekty, które mają kolumny.

## 2. Uruchomienie w Podman i pierwsze komendy `psql`

**Podman** uruchamia programy w **kontenerach**: izolowanych środowiskach zbudowanych z gotowego **obrazu**. Dzięki temu nie instalujesz PostgreSQL w systemie, a po zabawie usuwasz kontener jednym poleceniem. Jeśli znasz Dockera, polecenia są te same. Na macOS kontenery działają w małej maszynie wirtualnej Podmana, którą za pierwszym razem tworzy `podman machine init`, a uruchamia `podman machine start`.

Pierwsze polecenie tworzy i startuje serwer. Kolejne opcje mówią:

- `-d` — działaj w tle, `--name pg-sip` — nazwa, pod którą będziesz się do kontenera odwoływać,
- `-e` — zmienne środowiskowe, z których obraz tworzy przy pierwszym starcie użytkownika `sip`, jego hasło i bazę `sip`,
- `-p 127.0.0.1:5432:5432` — port `5432` kontenera jest dostępny na porcie `5432` twojego komputera, ale tylko dla programów na nim działających,
- `-v pg_sip_data:...` — **wolumen**, czyli katalog zarządzany przez Podmana, w którym leżą pliki bazy. Kontener można usunąć i utworzyć na nowo, a dane w wolumenie zostają.

Drugie polecenie uruchamia w działającym kontenerze program **`psql`** — terminalowego klienta PostgreSQL. `-U` to nazwa użytkownika, a `-d` nazwa bazy:

```console
$ podman run -d --name pg-sip \
    -e POSTGRES_USER=sip \
    -e POSTGRES_PASSWORD=dev \
    -e POSTGRES_DB=sip \
    -p 127.0.0.1:5432:5432 \
    -v pg_sip_data:/var/lib/postgresql/data \
    docker.io/library/postgres:17

$ podman exec -it pg-sip psql -U sip -d sip
```

Zobaczysz znak zachęty `sip=#`. Tu wpisujesz zapytania SQL. Polecenie może zajmować kilka linii i wykonuje się dopiero po średniku. Jeśli go zapomnisz, znak zachęty zmieni się na `sip-#`, co znaczy „czekam na resztę”. Z `psql` wychodzi się przez `\q`.

### Wczytanie danych startowych

`psql` działa wewnątrz kontenera, więc nie widzi plików z twojego komputera. Plik z danymi przekazujemy mu na wejście. W terminalu (nie w `psql`), będąc w katalogu `01-podstawy`, wykonaj:

```console
$ podman exec -i pg-sip psql -U sip -d sip < sql/00-seed-sip.sql
```

Opcja `-i` przekazuje zawartość pliku do kontenera. Na końcu wyniku zobaczysz kilka linii `INSERT 0 …` z liczbą dodanych wierszy. Skrypt najpierw usuwa swoje tabele, jeśli istnieją, więc możesz go uruchomić ponownie, gdy chcesz wrócić do stanu początkowego po ćwiczeniach.

### Polecenia `psql`

Polecenia zaczynające się od `\` obsługuje sam klient `psql`, a nie serwer. Nie kończy się ich średnikiem i nie zadziałają w kodzie aplikacji ani w innym kliencie. Na początek przydadzą się:

```sql
\l
\dn
\dt sip.*
\d+ sip.linie
\timing on
\x auto
```

| Polecenie | Co robi |
|---|---|
| `\l` | lista baz danych |
| `\dn` | lista schematów |
| `\dt sip.*` | lista tabel w schemacie `sip` |
| `\d+ sip.linie` | pełny opis kolumn, typów, więzów (*constraints*, reguł pilnowanych przez bazę) i indeksów |
| `\timing on` | mierzy czas wykonania każdego zapytania |
| `\x auto` | gdy wiersz nie mieści się na ekranie, pokazuje jego kolumny jedną pod drugą |

Komentarze `--` dopisuj w tej samej linii tylko przy zapytaniach SQL. Przy poleceniach z `\` psql potraktuje je jako kolejne argumenty i ostrzeże: `extra argument "--" ignored`.

### Schemat i `search_path`

Własny schemat tworzy się poleceniem `CREATE SCHEMA`. Dodatek `IF NOT EXISTS` sprawia, że gdy schemat już jest (tak jak po wczytaniu danych startowych), zobaczysz tylko informację (`NOTICE`) zamiast błędu. Takie polecenia można bezpiecznie powtarzać w skryptach:

```sql
CREATE SCHEMA IF NOT EXISTS sip;
SET search_path TO sip, public;
```

Skoro tabele leżą w schematach, to co oznacza samo `linie`, bez `sip.`? O tym decyduje **`search_path`**: lista schematów, w których baza po kolei szuka tabel podanych bez nazwy schematu, podobnie jak powłoka szuka programów w `PATH`. Domyślnie jest to `"$user", public`: najpierw schemat o takiej samej nazwie jak użytkownik, potem `public`. W naszym przykładzie użytkownik i schemat nazywają się `sip`, więc `SELECT * FROM linie;` zadziała. Ten sam zapis u użytkownika o innej nazwie skończy się błędem `relation "linie" does not exist`. To częste źródło zdziwienia typu „u mnie działa”.

`SET` działa tylko do końca bieżącej sesji (jednego połączenia): następne połączenie, także z puli aplikacji (zbioru otwartych połączeń, które aplikacja wykorzystuje wielokrotnie), dostanie ustawienie domyślne. Na stałe zapiszesz je przez `ALTER ROLE sip SET search_path = sip, public;` (dla nowych połączeń; **rola** to w PostgreSQL konto użytkownika lub grupy) albo zrezygnujesz z niego, podając pełne nazwy, np. `sip.linie`. W przykładach używamy pełnych nazw.

## Ćwiczenia
1. Uruchom PostgreSQL 17 w Podmanie z trwałym wolumenem `pg_sip_data` i portem dostępnym tylko z `127.0.0.1`.
2. Utwórz schemat `sip` oraz schemat `audit` i sprawdź ich obecność komendą `\dn`.

<details><summary>Odpowiedź</summary>

```sql
CREATE SCHEMA IF NOT EXISTS sip;
CREATE SCHEMA IF NOT EXISTS audit;
\dn
```
</details>

## Ściągawka
| Pojęcie / komenda | Znaczenie |
|---|---|
| `schema` | Przestrzeń nazw wewnątrz jednej bazy (np. `sip`, `audit`) |
| `search_path` | Kolejność schematów przeszukiwanych przy krótkich nazwach tabel |
| `\d+ tabela` | Szczegółowa struktura tabeli: kolumny, indeksy i więzy |
| `\timing on` | Pokazuje czas wykonania zapytania w ms |

## Podsumowanie
1. Bazę deweloperską uruchamiaj z trwałym wolumenem i portem przypiętym do `127.0.0.1`: bez wolumenu dane znikną razem z kontenerem, a port na wszystkich adresach udostępnia bazę z hasłem `dev` całej sieci.
2. Wydzielaj własne schematy (`sip`, `audit`) zamiast trzymać wszystko w `public`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [0. SQL od absolutnego zera](00-sql-od-zera.md) · **Następny moduł:** [2. Typy danych w PostgreSQL — świadomy wybór](02-typy-danych.md) · [Spis treści](../README.md#część-1-fundamenty-i-sql)
