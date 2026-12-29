---
id: "5"
title: "Diagnostyka incydentów na żywo"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/04-planner-statystyki-joiny.md"
---

# 5. Diagnostyka incydentów na żywo

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [4. Jak myśli Query Planner: statystyki i algorytmy złączeń](04-planner-statystyki-joiny.md)
- **Cele nauki:**
  1. Diagnozować wolną bazę według stałego schematu, na podstawie `pg_stat_activity` i klasyfikacji **`wait_event_type` / `wait_event`**.
  2. Budować **drzewo blokad** (kto blokuje pozostałych) z `pg_blocking_pids`.
  3. Korzystać z widoku **`pg_stat_io`** (od PostgreSQL 16) oraz modułu **`auto_explain`** do zapisywania planów wolnych zapytań z ruchu produkcyjnego.

---

Godzina 08:15 w poniedziałek, szczyt komunikacyjny w SIP. Aplikacja zwraca `504`, a użycie procesora bazy wynosi 99% albo tylko 5% mimo 300 czekających połączeń. To dwa różne problemy. Restart usunie informacje potrzebne do diagnozy i opróżni cache, a przyczyna może wrócić. Ten moduł opisuje kolejność sprawdzeń, która pozwala szybko odróżnić te przypadki.

Bez ustalonej kolejności dyżurny zgaduje: dokłada zasoby, przerywa losowe sesje albo restartuje usługę i patrzy, czy pomogło. Tymczasem serwer sam pokazuje, na co czeka każdy proces, kto kogo blokuje i ile czyta z dysku, tyle że w kilku różnych widokach. Przejdziesz je od ogółu do szczegółu: najpierw rozkład oczekiwań, potem drzewo blokad, statystyki operacji dyskowych i na końcu plany wolnych zapytań zebrane prosto z ruchu, także tych, których nie da się powtórzyć ręcznie. Te zapytania warto przećwiczyć zawczasu i mieć pod ręką, bo w trakcie awarii nie ma czasu na ich układanie.

## 1. Jak to działa: klasyfikacja `wait_events` w `pg_stat_activity`

Każde połączenie obsługuje osobny proces, a widok `pg_stat_activity` pokazuje jeden wiersz na proces: co robi (`state`), jakie zapytanie wykonuje i na co czeka. Pierwsze pytanie brzmi: **na co czekają aktywne procesy?** Odpowiedź dają kolumny `wait_event_type` i `wait_event`. Trzy typy oczekiwania warto rozróżniać od razu: `Lock` to blokada na tabeli lub wierszu trzymana przez inną transakcję, `LWLock` to krótka wewnętrzna blokada chroniąca struktury w pamięci serwera, a `IO` to czekanie na dysk. Pusta wartość przy sesji `active` oznacza, że proces na nic nie czeka, więc liczy:

```mermaid
flowchart TD
    S["Incydent: aplikacja wolna / timeouty"] --> Q["Agregacja pg_stat_activity wg state + wait_event_type"]
    Q -->|"wait_event_type IS NULL (active)"| CPU["Wąskie gardło: CPU (zły plan, Seq Scan, brak indeksu)"]
    Q -->|"Lock"| LOCK["Zator blokad (DDL, długi UPDATE, idle in transaction)"]
    Q -->|"LWLock"| LW["Rywalizacja wewnętrzna (WALWrite, BufferMapping, zbyt wiele połączeń)"]
    Q -->|"IO"| IO["Wąskie gardło dysku (checkpoint spike, brak RAM, spill to disk)"]
```

Zacznij od zapytania:

```sql
SELECT
    state,
    wait_event_type,
    wait_event,
    count(*) AS sesje
FROM pg_stat_activity
WHERE backend_type = 'client backend'
  AND pid <> pg_backend_pid()
GROUP BY state, wait_event_type, wait_event
ORDER BY sesje DESC;
```

Wynik to jedna chwila, więc uruchom zapytanie kilka razy. Jak go czytać:
- Mnóstwo sesji `active` z `wait_event_type IS NULL` → procesy prawdopodobnie zajmują procesor (szukaj najbardziej obciążających zapytań w `pg_stat_statements` i planów w `auto_explain`).
- Mnóstwo sesji `active` z `wait_event_type = 'Lock'` → zator blokad (zbuduj drzewo blokad z sekcji 2).
- Dominuje `LWLock` (`WALWrite`, `LockManager`, `ProcArray`) → zbyt wiele równoczesnych połączeń lub nasycenie WAL (zob. moduł 3 i moduł 6 o PgBouncerze).
- Dominuje `IO` (`DataFileRead`, `BufFileWrite`) → brak miejsca w cache, masowe skany z dysku albo *spill to disk*.

## 2. Drzewo blokad — znalezienie prawdziwego winowajcy (Root Blocker)

Gdy 80 sesji wisi na `Lock`, przerwanie jednej z nich nie pomoże. Trzeba znaleźć **korzeń drzewa blokad**, czyli sesję, która sama nie jest przez nikogo blokowana, ale blokuje wszystkich poniżej (często jest to zapomniane `idle in transaction`). Czasem lepiej przerwać kogoś z poziomu 1: `ALTER TABLE`, który sam czeka, ale zatrzymuje wszystkich za sobą.

Poniższe zapytanie rekurencyjne buduje hierarchię blokad:

```sql
WITH RECURSIVE blokady AS (
    SELECT
        pid,
        usename,
        state,
        now() - xact_start AS czas_tx,
        pg_blocking_pids(pid) AS blokujacy,
        left(query, 80) AS zapytanie
    FROM pg_stat_activity
    WHERE cardinality(pg_blocking_pids(pid)) > 0
       OR pid IN (
           SELECT unnest(pg_blocking_pids(pid))
           FROM pg_stat_activity
       )
),
drzewo AS (
    SELECT
        pid,
        usename,
        state,
        czas_tx,
        zapytanie,
        0 AS poziom,
        pid::text AS sciezka
    FROM blokady
    WHERE cardinality(blokujacy) = 0

    UNION ALL

    SELECT
        b.pid,
        b.usename,
        b.state,
        b.czas_tx,
        b.zapytanie,
        d.poziom + 1,
        d.sciezka || ' -> ' || b.pid
    FROM blokady b
    JOIN drzewo d ON d.pid = ANY(b.blokujacy)
)
SELECT
    repeat('  ', poziom) || pid AS drzewo_pid,
    state,
    czas_tx,
    zapytanie
FROM drzewo
ORDER BY sciezka;
```

Pierwsze CTE (`blokady`) zbiera sesje zablokowane i te, które kogoś blokują. Drugie (`drzewo`) zaczyna od korzeni, czyli tych z pustą listą blokujących, i dokłada pod nimi sesje czekające. Dla trzech sesji (otwarta transakcja po zwykłym `SELECT`, potem `ALTER TABLE`, potem jeszcze jeden `SELECT`) wynik wygląda tak:

```text
 drzewo_pid |        state        |     czas_tx     |                  zapytanie
------------+---------------------+-----------------+---------------------------------------------
 4434       | idle in transaction | 00:00:04.085399 | SELECT count(*) FROM sip.przystanki;
   4437     | active              | 00:00:03.022964 | ALTER TABLE sip.przystanki ADD COLUMN x int
     4439   | active              | 00:00:01.017622 | SELECT count(*) FROM sip.przystanki
(3 rows)
```

Ostatni `SELECT` nie koliduje z pierwszym. Czeka, bo stoi w kolejce za `ALTER TABLE`, a ten czeka na zapomnianą transakcję.

Gdy zidentyfikujesz PID korzenia (`poziom = 0`), najpierw sprawdź, co ta sesja robi, bo przerwanie wycofa jej pracę. Potem użyj `SELECT pg_cancel_backend(<pid>);` (przerywa bieżące zapytanie), a dla sesji `idle in transaction` `SELECT pg_terminate_backend(<pid>);` (rozłącza sesję i zwalnia blokady). Kolumna `zapytanie` dla sesji `idle in transaction` pokazuje ostatnie zapytanie, niekoniecznie to, które założyło blokadę. Scenariusz do przećwiczenia jest w [Lab 2 części 6](../06-rozszerzenia-i-laboratoria/06-lab-deadlock-lock-queue.md).

## 3. `pg_stat_io` (od PostgreSQL 16) — pełny obraz operacji dyskowych

Od PostgreSQL 16 widok **`pg_stat_io`** dzieli operacje I/O według typu procesu (`backend_type`), obiektu (`relation` vs `temp relation`) i kontekstu (`normal`, `vacuum`, `bulkread`, `bulkwrite`). Z `track_io_timing = on` podaje także czasy w milisekundach. `temp relation` oznacza tu tabele tymczasowe (`CREATE TEMP TABLE`); plików, które sortowanie i haszowanie zapisują po przekroczeniu `work_mem`, ten widok nie liczy.

W kolumnach: `hits` to strony znalezione w `shared_buffers`, `reads` strony, które trzeba było sprowadzić z systemu operacyjnego, `writes` strony zapisane, a `evictions` strony usunięte z pamięci, żeby zrobić miejsce na inne. Liczby sumują się od ostatniego wyzerowania statystyk.

Przykładowe zapytanie:

```sql
SELECT
    backend_type,
    object,
    context,
    reads,
    hits,
    writes,
    evictions
FROM pg_stat_io
WHERE reads > 0 OR hits > 0
ORDER BY hits DESC
LIMIT 8;
```

Wynik z `postgres:17`:

```text
    backend_type     |  object  |  context  | reads |  hits  | writes | evictions
---------------------+----------+-----------+-------+--------+--------+-----------
 client backend      | relation | normal    |   639 | 207560 |      0 |         0
 standalone backend  | relation | normal    |   537 |  90495 |   1023 |         0
 standalone backend  | relation | vacuum    |     9 |    927 |      0 |         0
 client backend      | relation | vacuum    |     0 |    493 |      0 |         0
 standalone backend  | relation | bulkwrite |     0 |      7 |      0 |         0
 autovacuum launcher | relation | normal    |     1 |      0 |      0 |         0
```

Na co patrzeć w `pg_stat_io` podczas awarii?
- Wysokie `evictions` w `client backend / relation / normal` → `shared_buffers` mogą być za małe na często używane dane (strony są ciągle usuwane z pamięci).
- Wysokie `writes` w `client backend / temp relation` → tabele tymczasowe nie mieszczą się w `temp_buffers`. Za małe `work_mem` widać gdzie indziej: w `pg_stat_database` (`temp_files`, `temp_bytes`), w `temp_blks_written` z `pg_stat_statements` i w logu przy `log_temp_files`.
- Wysokie `writes` w `client backend / relation / normal` (zamiast `checkpointer` / `background writer`) → backendy muszą same wypychać brudne strony z pamięci, bo `bgwriter` nie nadąża.

## 4. `auto_explain` + `pg_stat_statements` — złapanie planu z produkcji

Zapytanie w aplikacji trwało 4 sekundy, ale uruchomione ręcznie w `psql` trwa 3 ms, bo dane są już w cache albo parametry są inne. Moduł **`auto_explain`** zapisuje w logu PostgreSQL plan zapytania, które przekroczyło ustawiony czas.

Przykładowa konfiguracja (w `postgresql.conf` z `shared_preload_libraries = 'pg_stat_statements,auto_explain'`):

```ini
auto_explain.log_min_duration = '500ms'
auto_explain.log_analyze = on
auto_explain.log_buffers = on
auto_explain.log_timing = off          # minimalny narzut CPU w ruchu produkcyjnym!
auto_explain.log_nested_statements = on
auto_explain.sample_rate = 0.25        # próbkowanie 25% zapytań, żeby nie zalać logów
```

Przy `sample_rate = 0.25` moduł pominie trzy na cztery zapytania, także te wolne. Plan w logu zawiera wartości z zapytania, więc log może zawierać dane osobowe.

Działanie modułu można zobaczyć bez restartu serwera, w jednej sesji superużytkownika. `LOAD` włącza go tylko dla niej, próg `0` obejmuje każde zapytanie, a `client_min_messages = log` pokazuje wpisy logu w `psql`:

```sql
LOAD 'auto_explain';
SET auto_explain.log_min_duration = 0;
SET auto_explain.log_analyze = on;
SET client_min_messages = log;
SELECT count(*) FROM sip.linie WHERE aktywna;
```

```text
LOG:  duration: 0.009 ms  plan:
Query Text: SELECT count(*) FROM sip.linie WHERE aktywna;
Aggregate  (cost=18.32..18.34 rows=1 width=8) (actual time=0.007..0.007 rows=1 loops=1)
  ->  Seq Scan on linie  (cost=0.00..17.40 rows=370 width=0) (actual time=0.004..0.004 rows=3 loops=1)
        Filter: aktywna
        Rows Removed by Filter: 1
```

Wpis zaczyna się od czasu wykonania i tekstu zapytania, a dalej jest plan taki jak z `EXPLAIN ANALYZE`. Widać w nim rozjazd: planer spodziewał się 370 wierszy, a filtr przeszły 3. Tak bywa przy maleńkiej tabeli, która nie miała jeszcze `ANALYZE` ani `VACUUM`: planer nie wie, ile jest w niej wierszy, i przyjmuje, że jest większa niż w rzeczywistości.

> **Pułapka:** Ustawienie `auto_explain.log_analyze = on` razem z `auto_explain.log_timing = on` i `sample_rate = 1.0` na bazie obsługującej dziesiątki tysięcy krótkich zapytań na sekundę potrafi dodać zauważalny narzut wywołań zegara systemowego. Wyłączenie `log_timing` (przy zachowaniu `log_buffers = on`) lub użycie `sample_rate` zmniejsza narzut, a nadal pokazuje liczbę czytanych buforów i rzeczywistych wierszy (`actual rows`).

Na koniec zajrzyj do `pg_stat_statements`: sortowanie po `total_exec_time` pokaże zapytania o największym łącznym czasie, a po `shared_blks_read + temp_blks_written` te, które najwięcej czytają i zapisują pliki tymczasowe:

```sql
SELECT
    calls,
    round(total_exec_time::numeric, 1) AS total_ms,
    shared_blks_read,
    temp_blks_written,
    left(query, 80) AS zapytanie
FROM pg_stat_statements
ORDER BY shared_blks_read + temp_blks_written DESC
LIMIT 5;
```

## Ćwiczenia

1. W `pg_stat_activity` widzisz 120 sesji w stanie `active` z `wait_event_type = 'LWLock'` i `wait_event = 'LockManager'`, a CPU bazy skoczyło do 95%. Co najprawdopodobniej dzieje się w bazie?
2. Jak odróżnisz w `pg_stat_io` problem z niedostatecznym `work_mem` od problemu z niedostatecznym `shared_buffers`?

<details><summary>Rozwiązania referencyjne</summary>

1. `LWLock: LockManager` oznacza rywalizację o wewnętrzną tablicę blokad PostgreSQL. Typowa przyczyna to duża liczba równoległych połączeń wykonujących zapytania dotykające tabel z wieloma indeksami lub partycjami. Każdy proces ma w PostgreSQL 17 tylko 16 miejsc na szybkie blokady (*fast-path*), a blokuje też każdy indeks i partycję, których planer dotknie; reszta trafia do wspólnej tablicy. Pomaga ograniczenie liczby połączeń przez PgBouncer, usunięcie zbędnych indeksów i warunek na kolumnę partycjonującą. Od PostgreSQL 18 liczba miejsc rośnie z `max_locks_per_transaction`.
2. Niedostatecznego `work_mem` w `pg_stat_io` nie widać: `temp relation` dotyczy tabel tymczasowych, a pliki sortowania i haszowania liczy `pg_stat_database` (`temp_files`, `temp_bytes`). Niedostateczne `shared_buffers` objawia się wysokim `evictions` oraz `reads` dla `object = 'relation'` i `context = 'normal'`.

</details>

## Ściągawka

| Widok / narzędzie | Na jakie pytanie odpowiada |
|---|---|
| `pg_stat_activity` (`wait_event_type`, `wait_event`) | Na co w tej chwili czekają sesje (CPU, Lock, LWLock, IO)? |
| `pg_blocking_pids(pid)` + CTE rekurencyjne | Która sesja blokuje pozostałe? |
| `pg_stat_io` (od PG 16) | Który typ procesu i jaki rodzaj operacji (normal / temp / vacuum) generuje I/O? |
| `auto_explain` | Jaki plan miało wolne zapytanie w trakcie incydentu? |
| `pg_stat_statements` | Który wzorzec zapytania zużywa najwięcej łącznego czasu lub I/O? |

## Podsumowanie

1. Diagnozę zaczynaj od agregacji `pg_stat_activity` po `state`, `wait_event_type` i `wait_event` — odróżnisz w ten sposób obciążenie procesora od blokad i I/O.
2. Przy zatorach `Lock` zbuduj drzewo blokad, aby znaleźć **korzeń** zamiast przerywać sesje, które tylko czekają.
3. Połączenie `pg_stat_io`, `pg_stat_statements` i próbkowanego `auto_explain` pokazuje, co obciąża bazę i jaki plan miały wolne zapytania.

<!-- nawigacja -->

---

**Poprzedni moduł:** [4. Jak myśli Query Planner: statystyki i algorytmy złączeń](04-planner-statystyki-joiny.md) · **Następny moduł:** [6. Connection Pooling: PgBouncer i integracja z Go](06-connection-pooling-pgbouncer.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
