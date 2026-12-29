# PostgreSQL

Tutorial dla programistów aplikacji: **od pierwszego `SELECT`, przez projektowanie schematu, zaawansowany SQL i transakcje, po wnętrze serwera, wysoką dostępność i rozszerzenia**. Przykłady opierają się na domenie **Systemów Informacji Pasażerskiej (SIP / GTFS)**: przystanki, linie, warianty tras, kursy, kalendarze i opóźnienia. Części 1–4 są dla każdego, kto pisze aplikacje korzystające z bazy, a części 5 i 6 także dla osób, które ją utrzymują.

Tutorial ma **52 moduły w 6 częściach**. Numeracja modułów zaczyna się od nowa w każdej części (w części 1 od zera). Części najlepiej przerabiać po kolei, bo późniejsze korzystają z pojęć i schematu z wcześniejszych. Ścieżki `sql/…` w częściach 1 i 2 odnoszą się do katalogu danej części.

Przykłady i opisy dotyczą **PostgreSQL 17**. Nowsze wersje (18 i 19) dodają funkcje i zmieniają część ustawień domyślnych; ważniejsze różnice są zaznaczone w tekście.

> **Informacja o sposobie powstania materiału:** Ten tutorial został przygotowany z asystą AI pod nadzorem merytorycznym autora. Wszystkie przykłady SQL, skrypty schematu, plany zapytań oraz kod integracji zostały uruchomione i zweryfikowane w praktyce na PostgreSQL 17. Mimo zachowania wysokiej staranności, zawsze warto podchodzić do materiałów z krytycznym spojrzeniem inżyniera — szczególnie przy wdrażaniu opisanych wzorców w środowiskach produkcyjnych.

## Spis treści

1. [Fundamenty i SQL](#część-1-fundamenty-i-sql)
2. [Projektowanie schematów i domena SIP](#część-2-projektowanie-schematów-i-domena-sip)
3. [Zaawansowany SQL, indeksy i wydajność](#część-3-zaawansowany-sql-indeksy-i-wydajność)
4. [Transakcje, migracje i integracja z Go](#część-4-transakcje-migracje-i-integracja-z-go)
5. [Internals, wysoka dostępność i diagnostyka](#część-5-internals-wysoka-dostępność-i-diagnostyka)
6. [Rozszerzenia i laboratoria „zepsuj i napraw”](#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)

## Część 1. Fundamenty i SQL

Uruchomienie PostgreSQL w Podmanie, `psql`, typy danych, więzy integralności, `JOIN`, `NULL`, upsert i `RETURNING`. Moduł 0 uczy SQL od zera. Dane startowe są w [`01-podstawy/sql/00-seed-sip.sql`](01-podstawy/sql/00-seed-sip.sql).

| Nr | Moduł | Poziom | Opis |
|----|-------|--------|------|
| 0 | [SQL od absolutnego zera](01-podstawy/00-sql-od-zera.md) | beginner | Tabela, wiersz, `PK`/`FK`, `SELECT`, `WHERE`, `AND`/`OR`, `ORDER BY`, `LIMIT`, `IS NULL`, `INSERT`/`UPDATE`/`DELETE`. |
| 1 | [Start z PostgreSQL i architektura logiczna](01-podstawy/01-start-podman-psql.md) | beginner | Podman, `psql`, klaster → baza → schemat → tabela. |
| 2 | [Typy danych w PostgreSQL — świadomy wybór](01-podstawy/02-typy-danych.md) | beginner | `numeric` vs `float`, `text`, `timestamptz`, `interval` (czas po północy `25:15:00`), `enum` vs słownik. |
| 3 | [Więzy integralności (Constraints)](01-podstawy/03-wiezy-integralnosci.md) | intermediate | `PK`, `FK` (`ON DELETE`), `UNIQUE NULLS NOT DISTINCT`, `CHECK`, `EXCLUDE USING gist`. |
| 4 | [SQL do sprawnego codziennego pisania: `JOIN`, `GROUP BY` i `NULL`](01-podstawy/04-sql-codzienny.md) | beginner | Kolejność logiczna, `INNER`/`LEFT JOIN`, `GROUP BY`, `HAVING`, `count(k.id)`, `FILTER (WHERE ...)`. |
| 5 | [Modyfikacja danych i bezpieczne operacje](01-podstawy/05-modyfikacja-danych.md) | intermediate | `ON CONFLICT` (upsert), `IS DISTINCT FROM`, `RETURNING`, soft vs hard delete. |

## Część 2. Projektowanie schematów i domena SIP

**Projektowanie baz relacyjnych**: od wymagań do ERD, normalizacja (1NF–3NF/BCNF) i denormalizacja, klucze, hierarchie (dworzec → peron → słupek), polimorfizm dla komunikatów pasażerskich, antywzorce, **`daterange`/`EXCLUDE`**, wersjonowanie rozkładów (`valid_time` i `transaction_time`), rozróżnienie **linia ≠ trasa ≠ wariant ≠ kurs** oraz praktyczny **PostGIS**. Pełny skrypt DDL i danych testowych dla części 2–6 jest w [`02-modelowanie/sql/01-sip-pelny-schemat.sql`](02-modelowanie/sql/01-sip-pelny-schemat.sql).

| Nr | Moduł | Poziom | Opis |
|----|-------|--------|------|
| 1 | [Od wymagań biznesowych do modelu ERD](02-modelowanie/01-wymagania-do-erd.md) | intermediate | Encje, relacje 1:1, 1:N, N:M, tabele łączące z atrybutami. |
| 2 | [Normalizacja (1NF–3NF/BCNF) — *dlaczego* dzielimy tabele](02-modelowanie/02-normalizacja.md) | intermediate | Anomalie insert/update/delete na przykładzie przystanków i gmin. |
| 3 | [Świadoma denormalizacja i kiedy łamać 3NF](02-modelowanie/03-denormalizacja.md) | advanced | Kolumny generowane, snapshoty historyczne, koszt spójności. |
| 4 | [Klucze główne: naturalne, syntetyczne i złożone](02-modelowanie/04-klucze-glowne.md) | intermediate | `bigint IDENTITY`, `UUIDv7` vs `UUIDv4`, klucze złożone, `public_id`. |
| 5 | [Hierarchie, drzewa i kolejność elementów](02-modelowanie/05-hierarchie-kolejnosc.md) | advanced | Adjacency list + recursive CTE, `ltree`, closure table, kolejność przystanków. |
| 6 | [Polimorfizm, EAV i `JSONB`](02-modelowanie/06-polimorfizm-eav-jsonb.md) | advanced | Komunikaty pasażerskie: Exclusive Arc vs tabele łączące vs `JSONB`. |
| 7 | [Antywzorce projektowe w relacyjnych bazach danych](02-modelowanie/07-antywzorce.md) | intermediate | Listy po przecinku, brak FK, OTLT, nadużywany `JSONB`, daty jako tekst. |
| 8 | [Czas, kalendarze i zakresy dat (`daterange`, `tstzrange`)](02-modelowanie/08-czas-kalendarze-zakresy.md) | advanced | `EXCLUDE USING gist`, kalendarze GTFS + wyjątki świąteczne. |
| 9 | [Wersjonowanie rozkładów, dane historyczne i audyt](02-modelowanie/09-wersjonowanie-audyt.md) | advanced | `valid_time` vs `transaction_time`, publikacja wersji, audit log. |
| 10 | [Modelowanie tras, wariantów, kursów i przesiadek](02-modelowanie/10-trasy-warianty-kursy-sip.md) | advanced | Linia ≠ trasa ≠ wariant ≠ kurs, `interval > 24h`, przesiadki. |
| 11 | [Praktyczne wprowadzenie do PostGIS dla aplikacji](02-modelowanie/11-postgis.md) | intermediate | `geography` vs `geometry` (SRID 4326), `LineString`, `GiST`, `ST_DWithin`. |

## Część 3. Zaawansowany SQL, indeksy i wydajność

Podzapytania, `WITH RECURSIVE`, funkcje okna (`LAG`/`LEAD`, `ROW_NUMBER`), `JSONB` z indeksem `GIN`, widoki zmaterializowane, `pg_trgm` i `unaccent` (wyszukiwarka przystanków z literówkami), paginacja `keyset`, indeksy (w tym **`BRIN`** pod historię GPS), `EXPLAIN (ANALYZE, BUFFERS)`, problem N+1 i partycjonowanie po dacie.

| Nr | Moduł | Poziom | Opis |
|----|-------|--------|------|
| 1 | [Podzapytania, CTE (`WITH`) i zapytania rekurencyjne](03-zaawansowany-sql/01-cte-rekurencja.md) | advanced | `EXISTS` vs `NOT IN` (pułapka `NULL`), `WITH RECURSIVE`, `CYCLE`. |
| 2 | [Funkcje oknowe (Window Functions)](03-zaawansowany-sql/02-window-functions.md) | advanced | `OVER`, `PARTITION BY`, `ROW_NUMBER`, `LAG`/`LEAD` (czasy odcinkowe). |
| 3 | [Praca z `JSONB`, tablicami i payloadami API](03-zaawansowany-sql/03-jsonb-tablice.md) | advanced | `@>`, `GIN`, `jsonb_build_object`, `jsonb_agg`. |
| 4 | [Widoki, widoki zmaterializowane i kolumny generowane](03-zaawansowany-sql/04-widoki-materializowane.md) | intermediate | `VIEW`, `MATERIALIZED VIEW` (`CONCURRENTLY`), `GENERATED STORED`. |
| 5 | [Wyszukiwanie tekstowe i paginacja `keyset`](03-zaawansowany-sql/05-wyszukiwanie-paginacja.md) | advanced | `pg_trgm`, `unaccent`, FTS, `keyset` zamiast `OFFSET`. |
| 6 | [Indeksy z perspektywy programisty](03-zaawansowany-sql/06-indeksy.md) | advanced | B-Tree, kolejność kolumn, partial, `INCLUDE`, `GIN`, `GiST`, `BRIN`. |
| 7 | [Czytanie `EXPLAIN (ANALYZE, BUFFERS)` bez bólu](03-zaawansowany-sql/07-explain-analyze.md) | advanced | Seq vs Index Scan, joins, estymaty vs rzeczywistość, `Buffers`. |
| 8 | [Optymalizacja typowych problemów aplikacyjnych](03-zaawansowany-sql/08-optymalizacja-aplikacji.md) | advanced | N+1, brakujące indeksy na FK, funkcje na kolumnie, `COUNT(*)`. |
| 9 | [Partycjonowanie tabel i retencja dużych danych](03-zaawansowany-sql/09-partycjonowanie.md) | advanced | `PARTITION BY RANGE`, *partition pruning*, szybkie `DROP TABLE`. |

## Część 4. Transakcje, migracje i integracja z Go

Transakcje i poziomy izolacji, blokady, `SKIP LOCKED` i blokowanie optymistyczne, `LISTEN`/`NOTIFY` i Transactional Outbox, migracje bez przestoju (*expand & contract*), dane testowe (`generate_series`), integracja z **Go (`pgx` i `sqlc`, mapowanie `SQLSTATE`)**, triggery PL/pgSQL, role i **Row-Level Security (RLS)** oraz codzienna higiena produkcyjna (`pg_dump`, `pg_stat_statements`, `VACUUM`/`ANALYZE`).

| Nr | Moduł | Poziom | Opis |
|----|-------|--------|------|
| 1 | [Transakcje, ACID i poziomy izolacji](04-transakcje-i-integracja/01-transakcje-izolacja.md) | advanced | `READ COMMITTED`, `REPEATABLE READ`, `SERIALIZABLE` + retry `40001`. |
| 2 | [Blokady, deadlocki i bezpieczne wzorce współbieżne](04-transakcje-i-integracja/02-blokady-skip-locked.md) | advanced | `FOR UPDATE`, `SKIP LOCKED`, optimistic locking (`wersja`), deadlocki. |
| 3 | [Zdarzenia z bazy: `LISTEN`/`NOTIFY` i Outbox](04-transakcje-i-integracja/03-listen-notify-outbox.md) | advanced | Powiadamianie aplikacji o zmianach, Transactional Outbox. |
| 4 | [Migracje schematu i bezpieczna ewolucja bazy](04-transakcje-i-integracja/04-migracje-zero-downtime.md) | advanced | `CREATE INDEX CONCURRENTLY`, `NOT VALID`, *expand & contract*. |
| 5 | [Testowanie schematu, zapytań i realistyczne dane](04-transakcje-i-integracja/05-testowanie-generate-series.md) | intermediate | `generate_series`, testy migracji, Go + Podman / `testcontainers-go`. |
| 6 | [Współpraca aplikacji (Go) z PostgreSQL](04-transakcje-i-integracja/06-integracja-go-pgx-sqlc.md) | advanced | `pgxpool`, `sqlc`, zapytania parametryzowane, mapowanie kodów `SQLSTATE`. |
| 7 | [Funkcje i triggery PL/pgSQL — kiedy warto](04-transakcje-i-integracja/07-plpgsql-triggery.md) | intermediate | `updated_at`, audit log, dlaczego nie pisać logiki biznesowej w triggerach. |
| 8 | [Role, uprawnienia i Row-Level Security (RLS)](04-transakcje-i-integracja/08-role-rls.md) | advanced | `sip_migrator` vs `sip_app_rw` vs `sip_analyst_ro`, izolacja przewoźników przez RLS. |
| 9 | [Codzienna higiena produkcyjna dla programisty](04-transakcje-i-integracja/09-higiena-produkcyjna.md) | intermediate | `pg_dump`/`pg_restore`, `pg_stat_statements`, podstawy `VACUUM`/`ANALYZE`. |

## Część 5. Internals, wysoka dostępność i diagnostyka

Dla osób, które utrzymują PostgreSQL na produkcji i chcą wiedzieć, jak działa od środka, jak diagnozować awarie i jak zapewnić wysoką dostępność (HA). Przykłady w większości zostały uruchomione na **`postgres:17`** w Podmanie, także z klientem w **Go (`pgx`)**.

**Środowisko.**

- **Silnik bazy:** `docker.io/library/postgres:17` w Podmanie (macOS Apple Silicon / Linux).
- **Klient aplikacyjny:** Go (`github.com/jackc/pgx/v5`) uruchamiany lokalnie lub w kontenerze `docker.io/library/golang:1.27`.
- **Komponenty HA / poolingu / backupu:** PgBouncer, replikacja strumieniowa i logiczna w kontenerach Podmana, `pg_basebackup`, `pgBackRest`, Patroni + `etcd` + HAProxy.

| Nr | Moduł | Poziom | Opis |
|----|-------|--------|------|
| 1 | [Strony 8 KB, MVCC, HOT updates i TOAST](05-internals-i-ha/01-mvcc-strony-hot-toast.md) | advanced | Fizyczny układ strony (`pageinspect`), `ctid`, `xmin`/`xmax`, HOT + `fillfactor`, VM/FSM, TOAST (`lz4` vs `pglz`). |
| 2 | [`autovacuum`, *bloat* i Transaction ID Wraparound](05-internals-i-ha/02-autovacuum-bloat-wraparound.md) | advanced | *Bloat* tabel i indeksów (`pgstattuple`), blokowanie czyszczenia, XID Wraparound (`age(relfrozenxid)`), strojenie `autovacuum`, `pg_repack`. |
| 3 | [WAL, checkpointy i architektura pamięci](05-internals-i-ha/03-wal-checkpointy-pamiec.md) | advanced | `shared_buffers` vs OS page cache, `bgwriter`, `pg_stat_checkpointer` (PG 17), `full_page_writes`, `synchronous_commit`. |
| 4 | [Jak myśli Query Planner: statystyki i algorytmy złączeń](05-internals-i-ha/04-planner-statystyki-joiny.md) | advanced | `pg_stats`, `CREATE STATISTICS` dla kolumn zależnych, Nested Loop / Hash / Merge Join, `work_mem`, *parallel query*. |
| 5 | [Diagnostyka incydentów na żywo](05-internals-i-ha/05-diagnostyka-na-zywo.md) | advanced | Diagnoza wolnej bazy, `wait_events`, drzewo blokad, `pg_stat_io` (od PG 16), `auto_explain`, `pg_stat_statements`. |
| 6 | [Connection Pooling: PgBouncer i integracja z Go](05-internals-i-ha/06-connection-pooling-pgbouncer.md) | advanced | Koszt połączeń, *session* vs *transaction* vs *statement pooling*, `pgx` (`QueryExecMode`), `LISTEN/NOTIFY`, `SET LOCAL` + RLS. |
| 7 | [Replikacja strumieniowa, logiczna i CDC](05-internals-i-ha/07-replikacja-streaming-logical.md) | advanced | Streaming Replication (async/sync, lag), Logical Replication, sloty replikacji (`max_slot_wal_keep_size`), wprowadzenie do CDC. |
| 8 | [Fizyczny backup i PITR (*Point-in-Time Recovery*)](05-internals-i-ha/08-backup-pitr-pgbackrest.md) | advanced | Ograniczenia `pg_dump`, `pg_basebackup`, archiwizacja WAL, PITR z `pgBackRest`, automatyzacja testów restore (RPO/RTO). |
| 9 | [Wysoka dostępność (HA) i failover z Patroni](05-internals-i-ha/09-ha-failover-patroni.md) | advanced | Architektura HA (PG + `etcd` + Patroni + HAProxy), *switchover* vs *failover*, *fencing* i ochrona przed *split-brain*. |
| 10 | [Aktualizacje major-version i hardening](05-internals-i-ha/10-upgrades-hardening.md) | advanced | `pg_upgrade --link` vs zero-downtime Logical Replication, `pg_hba.conf`, TLS/mTLS, `pgaudit`, checklista produkcyjna. |

## Część 6. Rozszerzenia i laboratoria „zepsuj i napraw”

Rozszerzenia (TimescaleDB, `pgvector`, routing i kafelki MVT w PostGIS/`pgRouting`, `pg_partman`, `postgres_fdw`, `pg_cron`), a potem trzy laboratoria awaryjne **„zepsuj i napraw”**, które korzystają z wiedzy z części 1–5.

**Środowisko.**

- **Baza bazowa:** `docker.io/library/postgres:17` w Podmanie (wspólny schemat [`02-modelowanie/sql/01-sip-pelny-schemat.sql`](02-modelowanie/sql/01-sip-pelny-schemat.sql)).
- **Obrazy z rozszerzeniami (moduły 1–3):** `timescale/timescaledb:latest-pg17`, `pgvector/pgvector:pg17`, `pgrouting/pgrouting:17-3.5-3.7`. Ten ostatni, podobnie jak `postgis/postgis:17-3.5`, jest publikowany tylko dla `amd64`, więc na Apple Silicon działa w emulacji.
- **Laboratoria (moduły 5–7):** `postgres:17` + `pgbench` + `pgstattuple` + `pg_basebackup` / archiwizacja WAL w Podmanie.

| Nr | Moduł | Poziom | Opis |
|----|-------|--------|------|
| 1 | [TimescaleDB dla telemetrii GPS i szeregów czasowych](06-rozszerzenia-i-laboratoria/01-timescaledb-telemetria-gps.md) | advanced | *Hypertables*, kompresja kolumnowa, *continuous aggregates*, polityki retencji vs natywne partycjonowanie. |
| 2 | [`pgvector` i wyszukiwanie hybrydowe (FTS + wektory)](06-rozszerzenia-i-laboratoria/02-pgvector-wyszukiwanie-hybrydowe.md) | advanced | Typ `vector`, metryki cosinus/L2, indeksy **HNSW** vs **IVFFlat**, wyszukiwanie hybrydowe **RRF** (FTS + `pgvector`). |
| 3 | [Zaawansowany PostGIS: `pgRouting` i kafelki MVT](06-rozszerzenia-i-laboratoria/03-zaawansowany-postgis-routing-mvt.md) | advanced | Graf sieci drogowej/przystankowej, Dijkstra/A* w `pgRouting`, upraszczanie geometrii, `ST_AsMVT`, indeksy `GiST`/`SP-GiST`. |
| 4 | [Automatyzacja i federacja: `pg_partman`, `postgres_fdw` i `pg_cron`](06-rozszerzenia-i-laboratoria/04-fdw-pg-partman-ekosystem.md) | advanced | Automatyczne partycje (`pg_partman`), odpytywanie zewnętrznych baz (`postgres_fdw` + *pushdown*), `pg_cron` vs scheduler aplikacyjny. |
| 5 | [Lab 1: Wywołanie i wyleczenie *bloatu* pod obciążeniem](06-rozszerzenia-i-laboratoria/05-lab-bloat-i-autovacuum.md) | advanced | Symulacja masowych `UPDATE` + `idle in transaction`, pomiar `pgstattuple`, naprawa online (`pg_repack`, `fillfactor`, `autovacuum`). |
| 6 | [Lab 2: Zator blokad i migracja, która zatrzymała produkcję](06-rozszerzenia-i-laboratoria/06-lab-deadlock-lock-queue.md) | advanced | Symulacja `ALTER TABLE` za długim `SELECT` (*lock queue*), diagnoza przez `pg_blocking_pids`, bezpieczne `lock_timeout` + `NOT VALID`. |
| 7 | [Lab 3: Awaria lidera, *replication lag* i odtworzenie PITR](06-rozszerzenia-i-laboratoria/07-lab-failover-i-pitr.md) | advanced | Symulacja awarii lidera, *read-your-writes* (LSN), celowy `DELETE` bez `WHERE` i odtworzenie bazy z wybranej chwili przez PITR. |
