---
id: "5"
title: "Lab 1: Wywołanie i wyleczenie bloatu pod obciążeniem"
difficulty: "advanced"
section: "06-rozszerzenia-i-laboratoria"
prerequisites:
  - "05-internals-i-ha/01-mvcc-strony-hot-toast.md"
  - "05-internals-i-ha/02-autovacuum-bloat-wraparound.md"
---

# 5. Lab 1: Wywołanie i wyleczenie *bloatu* pod obciążeniem

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [1. Strony 8 KB, MVCC, HOT updates i TOAST](../05-internals-i-ha/01-mvcc-strony-hot-toast.md) oraz [2. `autovacuum`, *bloat* i Transaction ID Wraparound](../05-internals-i-ha/02-autovacuum-bloat-wraparound.md)
- **Cele nauki:**
  1. Celowo powiększyć tabelę czterokrotnie (***table bloat***) przez masowe `UPDATE` i sesję `idle in transaction`, która zatrzymuje horyzont `xmin`.
  2. Zmierzyć wzrost rozmiaru i liczby czytanych stron za pomocą `pgstattuple` oraz `EXPLAIN (ANALYZE, BUFFERS)`.
  3. Naprawić tabelę i zabezpieczyć ją na przyszłość przez likwidację blokera, strojenie `fillfactor` + `autovacuum` oraz omówienie naprawy online (`pg_repack`).

---

W tym laboratorium tabela o stałej liczbie wierszy (`50 000`) urośnie w kilka sekund z **8,5 MB do 33 MB**, a `VACUUM` nie usunie martwych krotek, dopóki inna sesja trzyma stary snapshot.

O martwych wierszach łatwo przeczytać i uznać je za drobiazg, dopóki nie zobaczy się, jak szybko rośnie plik tabeli i jak niewiele w takiej sytuacji daje samo `VACUUM`. Na produkcji wygląda to tak: zapytania zwalniają, dysk się zapełnia, a liczba wierszy stoi w miejscu. Tutaj wywołasz ten stan celowo, na własnym kontenerze, gdzie niczego nie można zepsuć. Zmierzysz tabelę przed i po, znajdziesz sesję, która blokuje sprzątanie, odzyskasz miejsce i ustawisz tabelę tak, żeby problem trudniej wracał. Twoje liczby mogą się trochę różnić od podanych, ale proporcje powinny być podobne.

## 1. Krok 1 — Przygotowanie środowiska i tabeli bazowej (`postgres:17`)

Uruchom kontener `postgres:17` ze schematem SIP (polecenia z katalogu tego modułu; przed drugim poczekaj, aż serwer wystartuje). Z bazą łączysz się potem przez `podman exec -it pg-lab psql -U postgres`:

```console
$ podman run -d --name pg-lab -e POSTGRES_PASSWORD=postgres docker.io/library/postgres:17
$ podman exec -i pg-lab psql -U postgres < ../02-modelowanie/sql/01-sip-pelny-schemat.sql
```

Następnie włącz `pgstattuple` i stwórz tabelę symulującą bieżący stan 50 000 urządzeń / kursów z domyślnym `fillfactor = 100`:

```sql
CREATE EXTENSION IF NOT EXISTS pgstattuple;

DROP TABLE IF EXISTS sip.lab_bloat;
CREATE TABLE sip.lab_bloat (
    id             int PRIMARY KEY,
    pojazd_nr      text NOT NULL,
    opoznienie_sec int NOT NULL,
    opis           text NOT NULL
) WITH (autovacuum_enabled = off); -- wyłączone celowo na czas eksperymentu

INSERT INTO sip.lab_bloat
SELECT i, 'BUS-' || (i % 500), 0, repeat('x', 120)
FROM generate_series(1, 50000) AS i;

ANALYZE sip.lab_bloat;

SELECT pg_size_pretty(pg_relation_size('sip.lab_bloat')) AS size_before;
SELECT table_len, tuple_count, dead_tuple_count, dead_tuple_percent
FROM pgstattuple('sip.lab_bloat');
```

Stan początkowy na `postgres:17`:

```text
 size_before
-------------
 8512 kB

 table_len | tuple_count | dead_tuple_count | dead_tuple_percent
-----------+-------------+------------------+--------------------
   8716288 |       50000 |                0 |                  0
```

To punkt odniesienia: 50 000 żywych wierszy, żadnego martwego i około 8,5 MB na dysku. Z tymi liczbami porównasz tabelę po aktualizacjach.

## 2. Krok 2 — „Zepsuj”: sesja `idle in transaction` + fala `UPDATE`

Otwórz **drugie okno terminala** (Sesja B) i otwórz w nim transakcję, która odczytuje jeden wiersz, po czym **nic nie robi** (`idle in transaction`; tak zachowuje się aplikacja, która nie zamknęła transakcji przez `defer tx.Rollback(ctx)`). Poziom `REPEATABLE READ` jest tu potrzebny: trzyma jeden snapshot do końca transakcji. W domyślnym `READ COMMITTED` transakcja, która tylko odczytała dane, zwalnia go po zapytaniu i nie przeszkadza `VACUUM`:

```sql
-- Sesja B (zostaw otwarte!):
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT id FROM sip.lab_bloat WHERE id = 1;
```

Teraz w **pierwszym oknie** (Sesja A) uruchom trzy pełne aktualizacje (albo obciążenie z `pgbench` na własnym pliku skryptu) i sprawdź rozmiar tabeli:

```sql
-- Sesja A:
UPDATE sip.lab_bloat SET opoznienie_sec = opoznienie_sec + 1;
UPDATE sip.lab_bloat SET opoznienie_sec = opoznienie_sec + 1;
UPDATE sip.lab_bloat SET opoznienie_sec = opoznienie_sec + 1;

SELECT pg_size_pretty(pg_relation_size('sip.lab_bloat')) AS size_after_3_updates;
SELECT table_len, tuple_count, dead_tuple_count, dead_tuple_percent
FROM pgstattuple('sip.lab_bloat');
```

Ta sama liczba wierszy zajmuje teraz prawie **4× więcej miejsca (`33 MB` zamiast `8,5 MB`)**, a martwe są wszystkie poprzednie wersje wierszy:

```text
 size_after_3_updates
----------------------
 33 MB

 table_len | tuple_count | dead_tuple_count | dead_tuple_percent
-----------+-------------+------------------+--------------------
  34865152 |       50000 |           150000 |              69.27
```

Spróbuj teraz w Sesji A wykonać `VACUUM VERBOSE sip.lab_bloat;`. Zobaczysz `0 removed, 200000 remain, 150000 are dead but not yet removable`, dopóki Sesja B trzyma snapshot.

```mermaid
flowchart LR
    B["Sesja B: idle in transaction (trzyma stary xmin)"] -.->|"blokuje horyzont"| VAC["VACUUM / autovacuum"]
    A["Sesja A: 3x UPDATE (50k wierszy)"] -->|"nowe strony 8 KB"| BL["sip.lab_bloat: 8.5 MB -> 33 MB"]
```

## 3. Krok 3 — „Napraw”: znalezienie blokera, odzyskanie miejsca i profilaktyka

1. **Znajdź i zakończ bloker `idle in transaction`:**
   ```sql
   SELECT pid, state, now() - xact_start AS czas, backend_xmin, left(query, 60)
   FROM pg_stat_activity
   WHERE state = 'idle in transaction' AND backend_xmin IS NOT NULL;

   -- Zamknij problematyczną sesję:
   -- SELECT pg_terminate_backend(<pid>);
   ```

   Warunek `backend_xmin IS NOT NULL` pokaże sesję B tylko w `REPEATABLE READ`. Sesja, która w `READ COMMITTED` coś zapisała, też blokuje sprzątanie, ale ma ustawione `backend_xid`, więc na produkcji sprawdzaj obie kolumny.
   Po zamknięciu Sesji B ponowne `VACUUM sip.lab_bloat;` usunie martwe krotki i udostępni je w *Free Space Map*, ale **rozmiar pliku na dysku nadal pozostanie na poziomie ok. 33 MB**, a nowe wiersze będą wykorzystywać zwolnione miejsce.
2. **Odzyskaj miejsce na dysku:**
   - W labie (lub w oknie serwisowym) możesz porównać efekt przez `VACUUM FULL sip.lab_bloat;` (rozmiar wraca do `8512 kB`, ale pod blokadą `ACCESS EXCLUSIVE`).
   - Na działającej produkcji użyj **`pg_repack --table sip.lab_bloat -d postgres`** (przepisuje tabelę, blokując ją tylko na krótko na początku i na końcu). Narzędzie trzeba doinstalować i włączyć w bazie (od PostgreSQL 19 podobną operację wykonuje też wbudowane polecenie `REPACK (CONCURRENTLY)`):
     ```console
     $ podman exec pg-lab bash -c "apt-get update && apt-get install -y postgresql-17-repack"
     $ podman exec pg-lab psql -U postgres -c "CREATE EXTENSION pg_repack"
     $ podman exec -u postgres pg-lab pg_repack --table sip.lab_bloat -d postgres
     ```
3. **Zabezpiecz tabelę na przyszłość (HOT + częstszy `autovacuum` + limit czasu sesji):**
   ```sql
   ALTER TABLE sip.lab_bloat SET (
       fillfactor = 75,
       autovacuum_enabled = on,
       autovacuum_vacuum_scale_factor = 0.02,
       autovacuum_vacuum_threshold = 500
   );
   ```

   `fillfactor` dotyczy nowo zapisywanych stron, więc ustaw go przed `VACUUM FULL` lub `pg_repack`. Tabela nie wróci wtedy do 8,5 MB: z `fillfactor = 75` po `pg_repack` zajmuje w tym teście 11 MB (1429 stron), bo czwarta część każdej strony zostaje wolna na aktualizacje HOT.
   Limit dla roli aplikacyjnej:
   ```sql
   -- rola aplikacji z części 4 (moduł 8); w świeżym kontenerze najpierw: CREATE ROLE sip_app_rw;
   ALTER ROLE sip_app_rw SET idle_in_transaction_session_timeout = '15s';
   ```

## Ćwiczenia

1. Zrób `EXPLAIN (ANALYZE, BUFFERS) SELECT sum(opoznienie_sec) FROM sip.lab_bloat;` przed usunięciem bloatu i po nim — ile stron (`shared hit=...`) musiało przeczytać zapytanie przy 33 MB vs 8,5 MB?
2. Jak wygenerujesz ciągły ruch `UPDATE` za pomocą `pgbench`, aby przez 30 sekund obserwować pracę `autovacuum`?

<details><summary>Rozwiązania referencyjne</summary>

1. Przy rozmiarze `33 MB` pełny skan (`Seq Scan`) musi przeczytać ok. `4250` stron 8 KB (`Buffers: shared hit=4250`), podczas gdy po zmniejszeniu tabeli do `8512 kB` czyta tylko ok. `1064` strony — **4× mniej** dla tej samej liczby wierszy.
2. Zapisz plik `upd.sql` z treścią `UPDATE sip.lab_bloat SET opoznienie_sec = opoznienie_sec + 1 WHERE id = :aid;` (poprzedzone `\set aid random(1, 50000)`) i uruchom `pgbench -U postgres -n -c 8 -j 2 -T 30 -f upd.sql postgres`. `pgbench` jest w kontenerze, więc najpierw skopiuj do niego plik (`podman cp upd.sql pg-lab:/tmp/`), a potem wykonaj to polecenie przez `podman exec pg-lab`, podając ścieżkę `/tmp/upd.sql`.

</details>

## Ściągawka

| Etap labu | Polecenie / objaw |
|---|---|
| Pomiar przed i po | `pg_relation_size(...)` + `pgstattuple(...)` |
| Diagnoza blokera `VACUUM` | `pg_stat_activity WHERE backend_xmin IS NOT NULL` |
| Odzyskanie miejsca (produkcja) | `pg_repack --table ...` (dla indeksów: `REINDEX INDEX CONCURRENTLY`) |
| Profilaktyka | `fillfactor = 75` (HOT) + niższy `autovacuum_vacuum_scale_factor` + `idle_in_transaction_session_timeout = '15s'` |

## Podsumowanie

1. Trzy pełne `UPDATE` bez sprzątania powiększyły tabelę i koszt `Seq Scan` czterokrotnie.
2. Najpierw usuń przyczynę (transakcję ze starym snapshotem lub niezatwierdzonym zapisem, porzucony slot), zanim zaczniesz odzyskiwać miejsce.
3. Połączenie `fillfactor`, per-tabelowego `autovacuum` i `idle_in_transaction_session_timeout` ogranicza ryzyko, że *bloat* wróci.

<!-- nawigacja -->

---

**Poprzedni moduł:** [4. Automatyzacja i federacja: `pg_partman`, `postgres_fdw` i `pg_cron`](04-fdw-pg-partman-ekosystem.md) · **Następny moduł:** [6. Lab 2: Zator blokad i migracja, która zatrzymała produkcję](06-lab-deadlock-lock-queue.md) · [Spis treści](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)
