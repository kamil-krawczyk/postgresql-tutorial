---
id: "10"
title: "Aktualizacje major-version i hardening"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/09-ha-failover-patroni.md"
---

# 10. Aktualizacje major-version i hardening

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [9. Wysoka dostępność (HA) i failover z Patroni](09-ha-failover-patroni.md)
- **Cele nauki:**
  1. Zaplanować aktualizację między wersjami głównymi PostgreSQL (np. 16 → 17), wybierając między **`pg_upgrade --link`** a aktualizacją **przez Logical Replication**.
  2. Zabezpieczyć uwierzytelnianie i sieć (*hardening*): `pg_hba.conf`, **`scram-sha-256`**, **TLS/mTLS** (certyfikaty klienckie) oraz logowanie audytowe **`pgaudit`**.
  3. Korzystać z **listy kontrolnej** przed uruchomieniem nowego klastra.

---

Każda główna wersja PostgreSQL jest wspierana przez społeczność przez **5 lat**. Aktualizacja minor (np. 17.1 → 17.2) wymaga podmiany binariów, restartu i czasem kroków opisanych w informacjach o wydaniu. Skok major (np. 16 → 17) zmienia natomiast format katalogów systemowych. Zostawienie bazy na niewspieranej wersji albo z domyślnym, zbyt luźnym `pg_hba.conf` to typowe uwagi z audytów bezpieczeństwa.

Obie sprawy łatwo odkładać, bo na co dzień nic się nie dzieje. Aktualizacja robiona w pośpiechu, tuż przed końcem wsparcia, odbywa się bez próby na kopii i bez planu powrotu, a zbyt szeroka reguła w `pg_hba.conf` wychodzi na jaw dopiero po incydencie. W module porównasz dwie drogi na nową wersję główną pod kątem przestoju i ryzyka, ograniczysz połączenia sieciowe, włączysz ślad audytowy i dostaniesz listę kontrolną, która zbiera ustawienia z całej części 5, tak żeby uruchomienie klastra nie zależało od pamięci jednej osoby.

## 1. Aktualizacja major-version: `pg_upgrade --link` vs Logical Replication

Ponieważ nowa wersja główna inaczej zapisuje swoje katalogi, nie wystarczy podmienić programu i uruchomić go na starych plikach. Trzeba albo przekształcić klaster (`pg_upgrade`), albo przenieść dane do nowego (replikacja logiczna). Są więc dwa sposoby przejścia np. z PostgreSQL 16 na 17:

| Cecha | `pg_upgrade --link` | Logical Replication (zero-downtime) |
|---|---|---|
| Czas przestoju | Krótki (zwykle minuty; zależy od liczby tabel, a nie od rozmiaru danych) | Krótki (przełączenie aplikacji i synchronizacja sekwencji) |
| Jak działa | Tworzy twarde dowiązania (*hard links*) do plików tabel zamiast je kopiować | Stawia nowy klaster PG 17, replikuje tabele logicznie, potem przełącza ruch |
| Ryzyko / złożoność | Po starcie nowego klastra nie ma powrotu do starego, bo pliki są wspólne; potrzebny jest backup. Repliki trzeba zaktualizować osobno. Najpierw uruchom `pg_upgrade --check` | Wyższe: wymaga PK/REPLICA IDENTITY, nie replikuje DDL, a sekwencje potrafi zsynchronizować dopiero od PostgreSQL 19 |
| Po aktualizacji | **Uruchom `vacuumdb --all --analyze-in-stages`** | `ANALYZE` przed przełączeniem |

> **Pułapka (`pg_upgrade` i statystyki planera):** `pg_upgrade` **nie przenosi statystyk `pg_statistic`** przy aktualizacji do PostgreSQL 17 i starszych (od wersji 18 przenosi je, z wyjątkiem statystyk rozszerzonych). Jeśli wpuścisz ruch bez wykonania `vacuumdb --all --analyze-in-stages`, planer nie zna rozkładu danych i może wybrać bardzo wolne plany.

Przy aktualizacji przez Logical Replication pamiętaj o **synchronizacji sekwencji (`IDENTITY` / `SERIAL`)** tuż przed przełączeniem ruchu — inaczej pierwszy `INSERT` na nowym klastrze rzuci `duplicate key value violates unique constraint`.

## 2. Hardening sieci, `pg_hba.conf` i TLS / mTLS

W PostgreSQL 17 domyślnym algorytmem hashowania haseł jest **`scram-sha-256`** (sprawdzisz to poleceniem `SHOW password_encryption;`). Nie używaj przestarzałego `md5` ani `trust` dla połączeń sieciowych.

**Hardening** to zamykanie wszystkiego, co nie jest potrzebne. O tym, kto i skąd może się połączyć, decyduje plik `pg_hba.conf`. Każda linia to reguła: rodzaj połączenia (`local` to gniazdo na tym samym serwerze, `host` sieć, `hostssl` sieć z TLS, `hostnossl` sieć bez TLS), baza, użytkownik, adres i sposób uwierzytelnienia. **SCRAM** sprawdza hasło bez przesyłania go i bez przechowywania w postaci, która pozwalałaby się nim posłużyć, `peer` ufa nazwie użytkownika systemowego, a `reject` odrzuca.

Przykładowy `pg_hba.conf` (kolejność reguł ma znaczenie — wygrywa **pierwsze** dopasowanie):

```text
# TYPE      DATABASE        USER            ADDRESS         METHOD
local       all             postgres                        peer
# Odrzuć wszelkie nieszyfrowane połączenia sieciowe:
hostnossl   all             all             0.0.0.0/0       reject
hostnossl   all             all             ::/0            reject
# Replikacja wyłącznie po TLS z mTLS (weryfikacja certyfikatu klienta!):
hostssl     replication     repl_user       10.10.0.0/24    scram-sha-256 clientcert=verify-full
# Aplikacja Go / PgBouncer po TLS + SCRAM-SHA-256 z podsieci aplikacyjnej:
hostssl     sip             sip_app_rw      10.20.0.0/24    scram-sha-256
# Domyślne odrzucenie wszystkiego innego:
host        all             all             0.0.0.0/0       reject
```

**TLS** szyfruje połączenie i pozwala klientowi sprawdzić certyfikat serwera. W **mTLS** (obustronnym) serwer sprawdza też certyfikat klienta, więc samo wykradzione hasło nie wystarcza do połączenia. Po stronie konfiguracji serwera (`postgresql.conf`) wymuś TLS 1.3:

```ini
ssl = on
ssl_min_protocol_version = 'TLSv1.3'
ssl_cert_file = '/etc/postgres/certs/server.crt'
ssl_key_file  = '/etc/postgres/certs/server.key'
ssl_ca_file   = '/etc/postgres/certs/ca.crt'
```

Po stronie klienta Go (`pgx`) używaj **`sslmode=verify-full`**. Samo `sslmode=require` szyfruje ruch, ale **nie sprawdza tożsamości serwera**, więc nie chroni przed atakiem Man-in-the-Middle.

Po każdej zmianie `pg_hba.conf` sprawdź reguły i błędy składni, a potem załaduj plik przez `SELECT pg_reload_conf();` (restart nie jest potrzebny). Widok pokazuje zawartość pliku, a nie reguły aktualnie używane:

```sql
SELECT line_number, type, database, user_name, address, auth_method, error
FROM pg_hba_file_rules;
```

## 3. Audyt bezpieczeństwa z `pgaudit`

Wbudowane `log_statement = 'ddl'` zapisuje w logu zmiany schematu i uprawnień, ale w środowiskach regulowanych (finanse, sektor publiczny, dane osobowe) potrzebujesz szczegółowego śladu audytowego: kto i kiedy wykonał `GRANT`, zmienił rolę albo odczytał wrażliwą tabelę. Rozszerzenie **`pgaudit`** *(opisane na podstawie dokumentacji `pgaudit`; wymaga instalacji pakietu systemowego `postgresql-17-pgaudit` i wykonania `CREATE EXTENSION pgaudit;`)* zapisuje wybrane klasy operacji:

```ini
shared_preload_libraries = 'pg_stat_statements,auto_explain,pgaudit'
pgaudit.log = 'ddl, role, write'
pgaudit.role = 'audytor'       # odczyty tylko tych tabel, do których audytor ma SELECT
pgaudit.log_catalog = off
pgaudit.log_parameter = off    # unikaj logowania haseł i danych wrażliwych!
```

Klasy `ddl`, `role` i `write` nie obejmują odczytów, a klasa `read` zapisałaby każdy `SELECT`, co przy dużym ruchu daje ogromny log. Dlatego odczyty wrażliwych tabel rejestruje audyt obiektów: rola z `pgaudit.role` nie służy do logowania, tylko wskazuje tabele do śledzenia:

```sql
CREATE ROLE audytor NOLOGIN;
GRANT SELECT ON audit.zmiany TO audytor;
```

Od tej chwili `SELECT` z `audit.zmiany` wykonany przez dowolną rolę trafia do logu jako `AUDIT: OBJECT`. Log wysyłaj poza serwer, bo administrator bazy może zmienić pliki lokalne.

## 4. Checklista odbioru produkcyjnego klastra PostgreSQL

Każdy punkt listy chroni przed konkretną awarią lub incydentem z poprzednich modułów. Przy przeglądzie nie wystarczy sprawdzić, że ustawienie istnieje: dla kopii zapasowej i przełączania dowodem jest dopiero wykonana próba.

Lista do sprawdzenia przed uruchomieniem klastra PostgreSQL 17. Wartości są punktem startowym do zmierzenia na własnym obciążeniu:

1. **Pamięć i WAL:** `shared_buffers` (~25% RAM), `effective_cache_size` (~75% RAM), `max_wal_size` (min. `8GB`), `checkpoint_completion_target = 0.9`, `wal_compression = lz4`.
2. **Limity czasu sesji:** `idle_in_transaction_session_timeout = '15s'`, `lock_timeout = '5s'` (dla migracji), `statement_timeout` ustawiony per rola aplikacyjna (`sip_app_rw`).
3. **Diagnostyka:** włączone `pg_stat_statements`, `track_io_timing = on`, próbkowany `auto_explain`, `log_min_duration_statement`, `log_lock_waits = on`, `log_checkpoints = on`.
4. **Higiena `autovacuum`:** per-tabela `scale_factor` na często zmienianych tabelach (`outbox`, kolejki), alert na `age(datfrozenxid) > 500 000 000`.
5. **Pooling:** PgBouncer w trybie `transaction`, tryb zapytań `pgx` zgodny z poolerem, brak nadmiarowego `max_connections`.
6. **Replikacja i sloty:** ustawiony `max_slot_wal_keep_size`, alert na opóźnienie repliki (*replication lag*).
7. **Backup i PITR:** fizyczny backup (`pgBackRest`) + `archive_mode = on` + `archive_timeout` + automatyczny cotygodniowy test `restore`.
8. **HA:** 3 węzły `etcd`, Patroni z `watchdog`, HAProxy z `on-marked-down shutdown-sessions`, przetestowany *switchover* i *failover*.
9. **Bezpieczeństwo:** `hostnossl ... reject`, `TLSv1.3`, `scram-sha-256`, `sslmode=verify-full` w Go, zasada najmniejszych uprawnień (`sip_migrator` ≠ `sip_app_rw` ≠ `sip_analyst_ro`), `pgaudit` dla `ddl, role`.
10. **Sumy kontrolne danych:** klaster zainicjowany z `initdb --data-checksums` (wykrywa uszkodzenia stron na dysku; domyślne od PostgreSQL 18).

## Ćwiczenia

1. Dlaczego w `pgx` DSN z `sslmode=require` nie wystarcza w niezaufanej sieci i czym różni się od `sslmode=verify-full`?
2. Po udanej aktualizacji `pg_upgrade --link` z PostgreSQL 16 do 17 w nocy, rano o 08:00 wszystkie zapytania aplikacji wyraźnie zwolniły mimo identycznych indeksów. Jaki krok został pominięty w procedurze aktualizacji?

<details><summary>Rozwiązania referencyjne</summary>

1. `sslmode=require` wymusza szyfrowanie połączenia, ale **nie sprawdza certyfikatu CA ani nazwy hosta (CN/SAN)** — atakujący w sieci może podstawić własny serwer z samopodpisanym certyfikatem (Man-in-the-Middle). `sslmode=verify-full` weryfikuje zarówno łańcuch zaufania wobec zaufanego CA, jak i zgodność nazwy hosta z certyfikatem serwera.
2. Pominięto odbudowę statystyk planera (`vacuumdb --all --analyze-in-stages`). Po `pg_upgrade` katalog statystyk kolumn jest pusty, więc planer nie zna rozkładu danych i wybiera błędne plany (np. `Seq Scan` lub `Nested Loop` zamiast `Hash Join`).

</details>

## Ściągawka

| Obszar | Ustawienie / polecenie |
|---|---|
| Aktualizacja z krótkim przestojem | `pg_upgrade --check` → `pg_upgrade --link` → `vacuumdb --all --analyze-in-stages` |
| Aktualizacja z minimalnym przestojem | Logical Replication + ręczna synchronizacja sekwencji przed przełączeniem |
| Zabezpieczenie `pg_hba.conf` | `hostnossl all all 0.0.0.0/0 reject` + `hostssl ... scram-sha-256` + `clientcert=verify-full` |
| Klient Go (`pgx`) | `sslmode=verify-full` |
| Audyt | `pgaudit.log = 'ddl, role'` (z `log_parameter = off`) |
| Integralność dysku | `initdb --data-checksums` |

## Podsumowanie

1. Wybieraj `pg_upgrade --link` gdy masz kilkuminutowe okno serwisowe (pamiętając o `analyze-in-stages`), a Logical Replication tam, gdzie przestój musi być bliski zera.
2. Zamykaj wszelki ruch bez TLS przez `hostnossl ... reject`, wymuszaj `scram-sha-256` i `sslmode=verify-full` w Go, a operacje administracyjne rejestruj w `pgaudit`.
3. To koniec części 5. W [części 6](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw) są specjalistyczne rozszerzenia (TimescaleDB, `pgvector`, `pgRouting`/MVT, `pg_partman`/`postgres_fdw`) i trzy laboratoria awaryjne „zepsuj i napraw”.

<!-- nawigacja -->

---

**Poprzedni moduł:** [9. Wysoka dostępność (HA) i failover z Patroni](09-ha-failover-patroni.md) · **Następna część:** [6. Rozszerzenia i laboratoria „zepsuj i napraw”](../06-rozszerzenia-i-laboratoria/01-timescaledb-telemetria-gps.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
