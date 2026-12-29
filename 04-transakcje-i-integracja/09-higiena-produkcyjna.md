---
id: "9"
title: "Codzienna higiena produkcyjna dla programisty"
difficulty: "intermediate"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/08-role-rls.md"
---

# 9. Codzienna higiena produkcyjna dla programisty

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [8. Role, uprawnienia i Row-Level Security (RLS)](08-role-rls.md)
- **Cele nauki:**
  1. Znajdować zapytania, które zużywają najwięcej czasu bazy, za pomocą rozszerzenia **`pg_stat_statements`**.
  2. Rozumieć, jak kod aplikacji wpływa na **`VACUUM` / `autovacuum` i martwe krotki MVCC**.
  3. Mieć zestaw zapytań diagnostycznych na dyżur (wiszące transakcje, kto kogo blokuje, backup `pg_dump -Fc` → `pg_restore`).

---

Scenariusz: od kilku dni API odpowiada coraz wolniej, nikt niczego nie wdrażał, a obciążenie procesora bazy rośnie. Bez przygotowania zostaje zgadywanie: restart usługi, restart bazy, większa maszyna. Jeśli po restarcie jest lepiej tylko przez chwilę, przyczyna została na miejscu. Często jest nią zapytanie wywoływane tysiące razy, transakcja, której nikt nie zamknął, albo tabela, za którą nie nadąża sprzątanie martwych wierszy. Każdą z tych rzeczy baza potrafi pokazać sama, trzeba tylko wiedzieć, gdzie patrzeć.

Zespół bez osobnego administratora baz danych musi takie rzeczy wykryć sam. Ten moduł zbiera trzy rzeczy, które w tym pomagają: włączone **`pg_stat_statements`**, wiedzę, jak własny kod wpływa na **`autovacuum`**, oraz zapytania diagnostyczne na czas awarii. Na koniec sprawdzisz kopię zapasową przez odtworzenie, zanim będzie potrzebna.

## 1. `pg_stat_statements` — rentgen całej bazy w jednym zapytaniu

Rozszerzenie **`pg_stat_statements`** (`shared_preload_libraries = 'pg_stat_statements'` + `CREATE EXTENSION IF NOT EXISTS pg_stat_statements;`) zbiera statystyki wykonanych zapytań, łącząc te, które różnią się tylko wartościami parametrów. Zmiana `shared_preload_libraries` wymaga restartu serwera, więc włącz je przed awarią.

Gdy serwer bazy jest obciążony, zapytania o największym **łącznym czasie wykonania** (`total_exec_time`) pokazuje:

```sql
SELECT
    calls,
    round(total_exec_time::numeric, 1) AS total_ms,
    round(mean_exec_time::numeric, 2)  AS avg_ms,
    shared_blks_hit + shared_blks_read AS total_buffers,
    left(query, 90) AS wzorzec_zapytania
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 10;
```

`calls` to liczba wykonań, `total_ms` łączny czas, `avg_ms` średni, a `total_buffers` liczba stron przeczytanych z pamięci i spoza niej. W kolumnie z zapytaniem zamiast wartości stoją `$1`, `$2`, więc wszystkie wywołania z różnymi `id` są jednym wierszem, np. sześć odczytów przystanku po `id`:

```text
 calls |                    left
-------+--------------------------------------------
     6 | SELECT * FROM sip.przystanki WHERE id = $1
(1 row)
```

Liczy się iloczyn `calls` × `mean_exec_time`. Raport trwający `800 ms` raz na godzinę obciąża bazę mniej niż zapytanie trwające `3 ms`, wywoływane z pętli N+1 **20 000 razy na minutę**: to `60 000 ms` pracy na minutę, czyli stale zajęte jedno połączenie. Czas obejmuje też oczekiwanie na dysk i blokady, więc nie jest tym samym co zużycie procesora. Statystyki sumują się od ostatniego `pg_stat_statements_reset()`; żeby zobaczyć bieżący problem, porównaj dwa odczyty.

## 2. `VACUUM`, `ANALYZE` i martwe krotki — co musi wiedzieć programista Go?

Moduł 1 wyjaśniał, że w MVCC polecenie `UPDATE` oraz `DELETE` **nie kasuje fizycznie starej wersji wiersza od razu** (bo inne trwające w tej chwili transakcje mogą jej jeszcze potrzebować w swoim snapshocie). Gdy nikt już jej nie potrzebuje, staje się **martwą krotką (*dead tuple*)**.

W tle działa **`autovacuum`**, który uruchamia dwa zadania:
1. **`VACUUM`:** oznacza miejsce po martwych krotkach jako wolne do ponownego zapisu wewnątrz tabeli (zapobiegając puchnięciu tabeli — *table bloat* — oraz wyczerpaniu 32-bitowych identyfikatorów transakcji XID, których licznik inaczej by się przepełnił) i aktualizuje *Visibility Map* (mapę stron, na których wszystkie wiersze są widoczne dla każdego) potrzebną do `Index Only Scan`.
2. **`ANALYZE`:** pobiera próbkę tabeli i aktualizuje statystyki rozkładu kolumn dla planera zapytań.

Aplikacja może utrudnić mu pracę na dwa sposoby:

- **Wisząca transakcja `idle in transaction`:** dopóki **jedna** sesja trzyma snapshot sprzed 4 godzin albo ma w transakcji nadany identyfikator, **`VACUUM` nie usunie wersji wierszy, które stały się martwe później**, w żadnej tabeli tej bazy. Chronią przed tym `idle_in_transaction_session_timeout = '15s'` oraz `defer tx.Rollback(...)` w Go. Tak samo działa zapytanie trwające kilka godzin.
- **Zbyt rzadki `autovacuum` na często zmienianej tabeli (`sip.outbox`):** domyślnie `autovacuum` startuje po zmianie 20% tabeli (`autovacuum_vacuum_scale_factor = 0.2`). Przy milionie wierszy czeka więc na ok. 200 000 martwych krotek. Dla bardzo często aktualizowanych tabel (jak `outbox` czy sesje) obniż próg:
  ```sql
  ALTER TABLE sip.outbox SET (
      autovacuum_vacuum_scale_factor = 0.02,
      autovacuum_analyze_scale_factor = 0.02
  );
  ```

Czy `autovacuum` nadąża, pokazuje `pg_stat_user_tables`:

```sql
SELECT relname, n_live_tup, n_dead_tup, last_autovacuum
FROM pg_stat_user_tables
ORDER BY n_dead_tup DESC
LIMIT 5;
```

Dla tabeli testowej, z której usunięto 90 000 ze 100 000 wierszy, przy wyłączonym `autovacuum` zobaczysz `n_live_tup = 10000` i `n_dead_tup = 90000`. Po ręcznym `VACUUM` martwych jest 0, ale plik tabeli ma w naszym teście tyle samo co przedtem (3544 kB). Liczby w tym widoku są przybliżone i pojawiają się z sekundowym opóźnieniem.

> **Pułapka (`VACUUM` vs `VACUUM FULL`):** zwykły `VACUUM` **nie blokuje** odczytów ani zapisów. Zwolnione miejsce zostaje w pliku tabeli i czeka na nowe wiersze. Natomiast **`VACUUM FULL`** przepisuje tabelę do nowego pliku pod blokadą **`ACCESS EXCLUSIVE`**: wszystkie zapytania do niej czekają, a na dysku musi zmieścić się druga kopia. Nie uruchamiaj go w godzinach ruchu. Tabelę można zmniejszyć bez długiej blokady rozszerzeniem `pg_repack`, a od PostgreSQL 19 wbudowanym poleceniem `REPACK (CONCURRENTLY)`.

## 3. Dwa zapytania ratunkowe na dyżur + kopia zapasowa

Gdy endpointy w Go nagle zaczynają przekraczać timeouty, sprawdź otwarte transakcje i blokady w `pg_stat_activity`:

```sql
-- 1. Kto trzyma najdłużej otwarte transakcje lub blokuje inne sesje?
SELECT
    pid,
    usename,
    state,
    now() - xact_start AS czas_transakcji,
    pg_blocking_pids(pid) AS blokowany_przez_pidy,
    left(query, 80) AS zapytanie
FROM pg_stat_activity
WHERE xact_start IS NOT NULL AND pid <> pg_backend_pid()
ORDER BY xact_start ASC;

-- Łagodne przerwanie konkretnego zawieszonego zapytania (bez zabijania całej bazy!):
-- SELECT pg_cancel_backend(12345);
```

`czas_transakcji` pokazuje, od kiedy transakcja trwa, `state = idle in transaction` oznacza, że nic nie robi, a jej nie zakończono, a niepusta lista `blokowany_przez_pidy` wskazuje, na czyje blokady sesja czeka. Szukaj więc procesu, który sam na nikogo nie czeka, a pojawia się na listach innych.

**Kopia zapasowa** to regularny `pg_dump -Fc` wysyłany poza serwer oraz okresowy, automatyczny test `pg_restore` w nowym kontenerze. Kopia, której nikt nie odtworzył, może okazać się niekompletna. `pg_dump` nie obejmuje ról (zapisuje je `pg_dumpall --roles-only`), a dane od ostatniego zrzutu przepadają. Gdy to za dużo, potrzebna jest ciągła archiwizacja WAL (np. `pgBackRest`), która pozwala odtworzyć bazę z wybranej chwili (*Point-In-Time Recovery, PITR*).

Najprostsza próba odtworzenia z kontenera z części 1 wygląda tak. Zrzut powstaje w formacie `custom` (`-Fc`), a potem jest wczytywany do nowej, pustej bazy. `--exit-on-error` przerywa na pierwszym błędzie, zamiast zostawić po cichu niepełną bazę:

```console
$ podman exec pg-sip pg_dump -U sip -Fc -f /tmp/sip.dump sip
$ podman exec pg-sip createdb -U sip sip_test
$ podman exec pg-sip pg_restore -U sip -d sip_test --exit-on-error /tmp/sip.dump
$ podman exec pg-sip psql -U sip -d sip_test -c 'SELECT count(*) FROM sip.przystanki'
```

Brak błędów i zgodna liczba wierszy w najważniejszych tabelach to minimum. Plik zrzutu w prawdziwym środowisku trzeba wysłać poza serwer bazy.

## Ćwiczenia

1. **Diagnoza puchnącej tabeli `sip.outbox`:** tabela `sip.outbox` ma aktualnie tylko `15` wierszy (`SELECT count(*) FROM sip.outbox` = `15`, bo worker kasuje przetworzone wpisy co minutę), ale zajmuje na dysku **4,2 GB**, a zapytanie po `count(*)` trwa pół sekundy. Sprawdź `pg_stat_user_tables` (`n_dead_tup`) i wskaż dwie prawdopodobne przyczyny.
2. **`pg_cancel_backend` vs `pg_terminate_backend`:** czym różnią się te dwie funkcje administracyjne podczas przerywania problematycznej sesji na produkcji?

<details><summary>Rozwiązania referencyjne</summary>

1. To objaw *table bloat*: miliony martwych krotek (`n_dead_tup`) albo puste miejsce po już posprzątanych. Możliwe przyczyny: (a) wisząca od wielu godzin w systemie stara sesja `idle in transaction` (albo zapomniana transakcja przygotowana przez `PREPARE TRANSACTION` czy replika z `hot_standby_feedback = on`), która nie pozwala `autovacuum` usuwać martwych krotek, albo (b) zbyt rzadkie wyzwalanie `autovacuum` / wyczerpany limit kosztu I/O przy bardzo częstych `INSERT`+`DELETE`. Po usunięciu przyczyny plik się nie zmniejszy: potrzebne jest jeszcze `VACUUM FULL` lub `pg_repack`.
2. `pg_cancel_backend(pid)` przerywa **bieżące zapytanie** (jak `Ctrl+C`) i zostawia połączenie otwarte. Jeśli sesja wisi w stanie `idle in transaction` (nie wykonuje w tej chwili zapytania, ale trzyma blokady), `pg_cancel_backend` jej nie zamknie — wtedy używasz `pg_terminate_backend(pid)`, które rozłącza sesję i wycofuje jej wiszącą transakcję (`ROLLBACK`).

</details>

## Ściągawka

| Narzędzie / widok | Kiedy po nie sięgać |
|---|---|
| `pg_stat_statements` (`ORDER BY total_exec_time DESC`) | Przegląd po wdrożeniu i diagnoza obciążenia |
| `pg_stat_activity` + `pg_blocking_pids(pid)` | Diagnoza blokad i wiszących transakcji |
| `pg_stat_user_tables` (`n_live_tup`, `n_dead_tup`, `last_autovacuum`) | Kontrola pracy `autovacuum` i świeżości `ANALYZE` |
| `idle_in_transaction_session_timeout = '15s'` | Ochrona przed wstrzymaniem `VACUUM` przez zawieszonego klienta |
| `pg_dump -Fc` + testowy `pg_restore` (lub `pgBackRest` PITR) | Odtworzenie danych po awarii lub błędzie ludzkim |

## Podsumowanie

1. Włącz `pg_stat_statements` i optymalizuj w pierwszej kolejności te zapytania, które mają najwyższy łączny koszt `total_exec_time` oraz `shared_blks_hit + shared_blks_read`.
2. Zamykaj transakcje jak najszybciej, ustaw `idle_in_transaction_session_timeout` i obniż progi `autovacuum` na często zmienianych tabelach.
3. Tu kończą się części przeznaczone dla programisty aplikacji. Części 5 i 6 opisują wnętrze serwera, wysoką dostępność i rozszerzenia.

<!-- nawigacja -->

---

**Poprzedni moduł:** [8. Role, uprawnienia i Row-Level Security (RLS)](08-role-rls.md) · **Następna część:** [5. Internals, wysoka dostępność i diagnostyka](../05-internals-i-ha/01-mvcc-strony-hot-toast.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
