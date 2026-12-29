---
id: "4"
title: "Automatyzacja i federacja: pg_partman, postgres_fdw i pg_cron"
difficulty: "advanced"
section: "06-rozszerzenia-i-laboratoria"
prerequisites:
  - "06-rozszerzenia-i-laboratoria/03-zaawansowany-postgis-routing-mvt.md"
---

# 4. Automatyzacja i federacja: `pg_partman`, `postgres_fdw` i `pg_cron`

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [3. Zaawansowany PostGIS: `pgRouting` i kafelki MVT](03-zaawansowany-postgis-routing-mvt.md)
- **Cele nauki:**
  1. Zautomatyzować cykl życia natywnych partycji PostgreSQL (tworzenie z wyprzedzeniem i retencję) za pomocą **`pg_partman`**.
  2. Odpytywać tabele z innego klastra PostgreSQL za pomocą wbudowanego **`postgres_fdw`** i sprawdzać w `EXPLAIN (VERBOSE)`, czy działa ***pushdown*** (`WHERE`, `ORDER BY`, `JOIN`).
  3. Decydować, które zadania cykliczne uruchamiać w **`pg_cron`** wewnątrz bazy, a które zostawić w schedulerze aplikacyjnym (Go).

---

Partycje na kolejny miesiąc ktoś musi utworzyć, zanim się zacznie, a dane z drugiej bazy trzeba skądś odczytać. Ręczne wykonywanie takich zadań prędzej czy później zawiedzie. Trzy rozszerzenia przejmują tę pracę: `pg_partman` tworzy i usuwa partycje, `postgres_fdw` czyta tabele z innej bazy, a `pg_cron` uruchamia zadania według harmonogramu.

Pierwszym pomysłem bywa skrypt w cronie na którymś serwerze albo przenoszenie danych między bazami przez pliki. Jedno i drugie działa do pierwszej cichej awarii: zadanie przestaje się uruchamiać, a skutek widać dopiero, gdy zabraknie partycji albo raport pokazuje stare liczby. W module sprawdzisz, kiedy zapytanie do zdalnej tabeli przenosi przez sieć kilka wierszy, a kiedy wszystkie, oddasz partycje pod opiekę `pg_partman` i rozstrzygniesz, które zadania cykliczne powinny zostać w bazie, a które w aplikacji. Przy partycjach i zadaniach zobaczysz też, gdzie szukać oznak, że coś przestało działać, bo automat, którego nikt nie obserwuje, zawodzi tak samo po cichu jak zapomniany skrypt.

## 1. `postgres_fdw` — federacja i *pushdown*

**`postgres_fdw`** (*Foreign Data Wrapper*) jest wbudowany w standardowy obraz `docker.io/library/postgres:17`. Pozwala używać tabel z innego serwera PostgreSQL w zapytaniach tak jak lokalnych.

O wydajności decyduje ***pushdown***: czy PostgreSQL wyśle warunek `WHERE` i `ORDER BY` na zdalny serwer (i pobierze tylko 3 pasujące wiersze), czy ściągnie przez sieć milion wierszy i odfiltruje je lokalnie.

Przykład łączy się dla prostoty z tą samą bazą. Hasło w `USER MAPPING` jest zapisane jawnie w katalogu bazy, więc na produkcji użyj osobnej roli tylko do odczytu:

```sql
CREATE EXTENSION IF NOT EXISTS postgres_fdw;

CREATE SERVER srv_analityka
    FOREIGN DATA WRAPPER postgres_fdw
    OPTIONS (host '127.0.0.1', port '5432', dbname 'postgres');

CREATE USER MAPPING FOR postgres
    SERVER srv_analityka
    OPTIONS (user 'postgres', password 'postgres');

CREATE SCHEMA IF NOT EXISTS fdw_ext;

IMPORT FOREIGN SCHEMA sip
    LIMIT TO (linie, przewoznicy)
    FROM SERVER srv_analityka
    INTO fdw_ext;

EXPLAIN (VERBOSE, COSTS OFF)
SELECT numer, typ
FROM fdw_ext.linie
WHERE aktywna = true
ORDER BY numer;
```

Wynik z `postgres:17`: `WHERE` i `ORDER BY` trafiły na zdalny serwer:

```text
                                          QUERY PLAN
----------------------------------------------------------------------------------------------
 Foreign Scan on fdw_ext.linie
   Output: numer, typ
   Remote SQL: SELECT numer, typ FROM sip.linie WHERE (aktywna) ORDER BY numer ASC NULLS LAST
```

Nie wszystko da się wypchnąć. Warunek z funkcją, która może dać inny wynik na każdym serwerze, jest liczony lokalnie, po pobraniu całej tabeli:

```sql
EXPLAIN (VERBOSE, COSTS OFF)
SELECT numer FROM fdw_ext.linie WHERE numer = md5(random()::text);
```

```text
 Foreign Scan on fdw_ext.linie
   Output: numer
   Filter: (linie.numer = md5((random())::text))
   Remote SQL: SELECT numer FROM sip.linie
```

> **Pułapka (`postgres_fdw` i `use_remote_estimate`):** Jeśli łączysz (`JOIN`) lokalną tabelę ze zdalną tabelą FDW, domyślnie lokalny planer nie zna dokładnych statystyk zdalnej tabeli i może wybrać zły plan złączenia. Ustawienie `OPTIONS (use_remote_estimate 'true', fetch_size '1000')` na serwerze lub tabeli FDW nakazuje pobranie zdalnego kosztu przed wyborem planu. FDW pasuje do raportów i rzadkich odczytów słowników, a **nie** do zapytań, od których zależy każde żądanie: awaria lub spowolnienie zdalnej bazy przenosi się wtedy na lokalną.

## 2. `pg_partman` — automatyczne partycje bez awarii 1. dnia miesiąca

Gdy nikt nie utworzy partycji `sip.pozycje_2027_01`, pierwszy zapis w styczniu zakończy się błędem `ERROR: no partition of relation ... found for row`.

Rozszerzenie **`pg_partman`** *(wymaga instalacji pakietu, w obrazie `postgres:17` jest to `postgresql-17-partman`; przykład sprawdzono na wersji 5.x)* automatyzuje zarządzanie natywnymi partycjami `PARTITION BY RANGE`:
1. Tworzy z wyprzedzeniem określoną liczbę przyszłych partycji (`premake`, np. 4 miesiące naprzód).
2. Automatycznie odpina lub usuwa stare partycje po okresie retencji (`retention = '6 months'`).

Przykładowa rejestracja tabeli i cykliczna konserwacja:

```sql
CREATE SCHEMA IF NOT EXISTS partman;
CREATE EXTENSION IF NOT EXISTS pg_partman SCHEMA partman;

-- Istniejące partycje dostają nazwy, które nadałby pg_partman, żeby mógł je przejąć:
ALTER TABLE sip.pozycje_2026_11 RENAME TO pozycje_pojazdow_p20261101;
ALTER TABLE sip.pozycje_2026_12 RENAME TO pozycje_pojazdow_p20261201;

SELECT partman.create_parent(
    p_parent_table => 'sip.pozycje_pojazdow',
    p_control      => 'zarejestrowano_o',
    p_interval     => '1 month',
    p_premake      => 4
);

UPDATE partman.part_config
SET retention = '6 months',
    retention_keep_table = false
WHERE parent_table = 'sip.pozycje_pojazdow';

-- Wywoływane cyklicznie (np. co godzinę przez pg_cron):
SELECT partman.run_maintenance();
```

Zmiana nazw jest potrzebna, bo `create_parent` rozpoznaje gotowe partycje po nazwie. Przy starych nazwach próbowałby utworzyć partycje na listopad i grudzień 2026 drugi raz i skończyłby błędem nakładających się zakresów. Granice też muszą się zgadzać: wykonaj skrypt przy tej samej strefie czasowej sesji, w której powstały partycje (w schemacie SIP to UTC).

`create_parent` tworzy też partycję domyślną `sip.pozycje_pojazdow_default`. Gdy konserwacja przestanie działać, zapisy nie kończą się więc błędem, tylko trafiają do niej, a późniejsze dodanie właściwej partycji się nie uda, dopóki ich nie przeniesiesz. Ustaw alert na wynik `SELECT * FROM partman.check_default();`, który pokazuje takie wiersze.

## 3. `pg_cron` vs scheduler aplikacyjny w Go

**`pg_cron`** *(pakiet `postgresql-17-cron`; wymaga `shared_preload_libraries = 'pg_cron'` i restartu serwera)* uruchamia zadania SQL w PostgreSQL według składni crona (pięć pól: minuta, godzina, dzień miesiąca, miesiąc, dzień tygodnia). Godziny są domyślnie w UTC (GMT), a błędy trafiają tylko do tabeli `cron.job_run_details`, więc trzeba ją monitorować i czyścić:

```sql
-- w bazie wskazanej przez cron.database_name (domyślnie postgres):
CREATE EXTENSION IF NOT EXISTS pg_cron;

SELECT cron.schedule(
    'partman-maintenance',
    '0 * * * *',
    $$SELECT partman.run_maintenance()$$
);

SELECT cron.schedule(
    'odswiez-widok-opoznien',
    '*/10 * * * *',
    $$REFRESH MATERIALIZED VIEW CONCURRENTLY sip.mv_punktualnosc_dzienna$$
);
```

Drugie zadanie odświeża widok z [modułu 4 części 3](../03-zaawansowany-sql/04-widoki-materializowane.md). `cron.schedule` nie sprawdza, czy polecenie w ogóle się wykona, więc po dodaniu zadania zajrzyj do `cron.job_run_details`.

Kiedy używać **`pg_cron`**, a kiedy **schedulera w Go**?

| Zadanie | Lepsze miejsce | Dlaczego |
|---|---|---|
| `partman.run_maintenance()`, `REFRESH MATERIALIZED VIEW`, czyszczenie starych partycji | **`pg_cron`** | Zadania samej bazy, brak zależności od wdrożenia aplikacji |
| Wysyłanie e-maili/pushy, wywołania zewnętrznych API, złożona logika biznesowa, obsługa `sip.outbox` | **Scheduler / worker w Go** | Testy, metryki, ponawianie, brak długich transakcji w bazie |

## Ćwiczenia

1. Jak w `EXPLAIN (VERBOSE)` rozpoznasz, że filtr `WHERE` na tabeli `postgres_fdw` **nie** został wypchnięty (*pushed down*) na zdalny serwer?
2. Dlaczego w klastrze HA (Patroni) zadania `pg_cron` wymagają tej samej konfiguracji na każdym węźle?

<details><summary>Rozwiązania referencyjne</summary>

1. W linii `Remote SQL: SELECT ... FROM ...` zabraknie klauzuli `WHERE`, a bezpośrednio pod `Foreign Scan` pojawi się lokalny węzeł `Filter: (...)` — oznacza to, że PostgreSQL pobiera przez sieć całą tabelę i dopiero lokalnie odrzuca niepasujące wiersze (często dzieje się tak przy użyciu lokalnych funkcji lub `COLLATE`, których zdalny serwer nie gwarantuje).
2. `pg_cron` wykonuje zadania tylko na Primary. Po *failoverze* zadania przejmuje nowy lider. Tabelę `cron.job` dostaje razem z resztą klastra przez replikację strumieniową, ale pakiet `pg_cron`, wpis w `shared_preload_libraries` i ustawienie `cron.database_name` to konfiguracja serwera, której replikacja nie przenosi: musi być taka sama na każdym węźle.

</details>

## Ściągawka

| Rozszerzenie | Rola w ekosystemie |
|---|---|
| `postgres_fdw` | Odpytywanie innych baz PostgreSQL; sprawdzaj `Remote SQL:` w `EXPLAIN (VERBOSE)` |
| `IMPORT FOREIGN SCHEMA` | Automatyczne utworzenie definicji tabel zdalnych bez ręcznego przepisywania kolumn |
| `pg_partman` | Automatyczne tworzenie przyszłych partycji (`premake`) i retencja starych |
| `pg_cron` | Harmonogram dla zadań samej bazy (`run_maintenance`, `REFRESH MATERIALIZED VIEW`) |

## Podsumowanie

1. `postgres_fdw` pasuje do raportów i słowników; sprawdzaj *pushdown* w `EXPLAIN (VERBOSE)` i nie uzależniaj od niego zwykłych żądań aplikacji.
2. `pg_partman` tworzy partycje z wyprzedzeniem i usuwa stare dane, o ile jego konserwacja działa.
3. Trzymaj w `pg_cron` tylko zadania utrzymaniowe bazy, a logikę domenową i integracje zostaw w serwisach Go.

<!-- nawigacja -->

---

**Poprzedni moduł:** [3. Zaawansowany PostGIS: `pgRouting` i kafelki MVT](03-zaawansowany-postgis-routing-mvt.md) · **Następny moduł:** [5. Lab 1: Wywołanie i wyleczenie *bloatu* pod obciążeniem](05-lab-bloat-i-autovacuum.md) · [Spis treści](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)
