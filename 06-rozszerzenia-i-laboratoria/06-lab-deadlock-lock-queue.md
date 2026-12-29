---
id: "6"
title: "Lab 2: Zator blokad i migracja, która zatrzymała produkcję"
difficulty: "advanced"
section: "06-rozszerzenia-i-laboratoria"
prerequisites:
  - "04-transakcje-i-integracja/04-migracje-zero-downtime.md"
  - "05-internals-i-ha/05-diagnostyka-na-zywo.md"
---

# 6. Lab 2: Zator blokad i migracja, która zatrzymała produkcję

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [4. Migracje schematu i bezpieczna ewolucja bazy](../04-transakcje-i-integracja/04-migracje-zero-downtime.md) oraz [5. Diagnostyka incydentów na żywo](../05-internals-i-ha/05-diagnostyka-na-zywo.md)
- **Cele nauki:**
  1. Zobaczyć efekt **kolejki blokad (*lock queue*)**, w którym krótkie `ALTER TABLE` oczekujące za jednym długim `SELECT`-em zatrzymuje **wszystkie** nowe `SELECT`-y i `UPDATE`-y aplikacji.
  2. Zdiagnozować zator za pomocą `pg_stat_activity` i `pg_blocking_pids(pid)`.
  3. Wykonać tę samą migrację bez zatoru, z **`SET LOCAL lock_timeout`** i ponawianiem, oraz dodać więzy przez **`NOT VALID` + `VALIDATE CONSTRAINT`**.

---

Migracja `ALTER TABLE sip.linie ADD COLUMN ...` sama trwa około milisekundy, a mimo to potrafi **zatrzymać całą aplikację na kilka minut**. Powodem nie jest praca, którą wykonuje, ale kolejka, w której czeka.

Tak się dzieje, gdy migrację sprawdzono tylko na bazie bez ruchu: na laptopie nikt nie trzyma długiego zapytania, więc `ALTER TABLE` przechodzi od razu. Na produkcji wystarczy raport, eksport albo zapomniana transakcja, żeby za migracją ustawiła się kolejka. Z zewnątrz wygląda to jak awaria całej bazy, bo żądania przekraczają limit czasu, choć procesor nie ma co robić. W laboratorium odtworzysz taki zator kilkoma sesjami, odczytasz z `pg_stat_activity`, kto kogo blokuje, przerwiesz właściwy proces i wykonasz zmianę schematu w sposób, który w najgorszym razie sam zrezygnuje, zamiast wstrzymać aplikację.

## 1. Jak to działa: efekt *Lock Queue*

1. **Sesja 1 (raport):** wykonuje długi `SELECT` na `sip.linie`, trzymając blokadę `ACCESS SHARE` (która normalnie nie przeszkadza innym `SELECT`-om ani `UPDATE`-om).
2. **Sesja 2 (migracja):** uruchamia `ALTER TABLE sip.linie ...`, który potrzebuje najsilniejszej blokady **`ACCESS EXCLUSIVE`**. Ponieważ Sesja 1 trzyma `ACCESS SHARE`, Sesja 2 **staje w kolejce**.
3. **Sesja 3, 4, 5… (aplikacja Go):** wysyłają zwykłe `SELECT` lub `UPDATE`. W PostgreSQL o kolejności decyduje kolejka: nowe `SELECT`-y widzą, że w kolejce czeka `ACCESS EXCLUSIVE`, więc **stają ZA migracją** — mimo że same mogłyby działać równolegle z Sesją 1.

Nowe żądanie jest porównywane nie tylko z blokadami już przyznanymi, ale też z żądaniami, które czekają przed nim. Bez tej zasady ciągły strumień krótkich `SELECT`-ów mógłby w nieskończoność odsuwać `ALTER TABLE`. Ceną jest to, że jedno czekające `ACCESS EXCLUSIVE` wstrzymuje cały ruch na tabeli tak długo, jak samo czeka.

```mermaid
flowchart LR
    S1["Sesja 1: długi SELECT (ACCESS SHARE)"] -->|"blokuje"| S2["Sesja 2: ALTER TABLE (czeka na ACCESS EXCLUSIVE)"]
    S2 -->|"blokuje kolejkę!"| S3["Sesja 3..N: zwykłe SELECT / UPDATE aplikacji"]
```

## 2. Krok 1 — „Zepsuj”: reprodukcja *Lock Queue* na `postgres:17`

Potrzebny jest kontener `pg-lab` ze schematem SIP z [Lab 1](05-lab-bloat-i-autovacuum.md). Uruchom w jednym skrypcie trzy równoczesne sesje (czwarta odczytuje `pg_stat_activity`). Sesje 1–3 działają w tle (`&`) z wyciszonym wyjściem, a `sleep 0.5` między nimi pilnuje, żeby trafiały do kolejki w tej kolejności:

```console
# Sesja 1: długi SELECT (trzyma ACCESS SHARE przez 4 sekundy)
$ podman exec pg-lab psql -U postgres \
    -c "BEGIN; SELECT count(*) FROM sip.linie; SELECT pg_sleep(4); COMMIT;" >/dev/null 2>&1 &
$ sleep 0.5

# Sesja 2: pozornie szybkie ALTER TABLE (staje w kolejce po ACCESS EXCLUSIVE)
$ podman exec pg-lab psql -U postgres \
    -c "ALTER TABLE sip.linie ADD COLUMN IF NOT EXISTS kolor_test text;" >/dev/null 2>&1 &
$ sleep 0.5

# Sesja 3: zwykły SELECT aplikacji (zablokowany za ALTER TABLE!)
$ podman exec pg-lab psql -U postgres \
    -c "SELECT count(*) FROM sip.linie;" >/dev/null 2>&1 &
$ sleep 0.5

# Sesja 4 (diagnostyka):
$ podman exec pg-lab psql -U postgres -c "
SELECT pid, state, wait_event_type, wait_event,
       pg_blocking_pids(pid) AS blocked_by,
       left(query, 55) AS query
FROM pg_stat_activity
WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()
ORDER BY xact_start;"
```

Wynik z `postgres:17` pokazuje łańcuch blokad `90 -> 92 -> 94`:

```text
 pid | state  | wait_event_type | wait_event | blocked_by |                          query
-----+--------+-----------------+------------+------------+---------------------------------------------------------
  90 | active | Timeout         | PgSleep    | {}         | BEGIN; SELECT count(*) FROM sip.linie; SELECT pg_sleep(
  92 | active | Lock            | relation   | {90}       | ALTER TABLE sip.linie ADD COLUMN IF NOT EXISTS kolor_te
  94 | active | Lock            | relation   | {92}       | SELECT count(*) FROM sip.linie;
```

PID `94`, czyli zwykły `SELECT count(*) FROM sip.linie;`, czeka na `Lock / relation`. Blokuje go PID `92` (`ALTER TABLE`), który sam czeka na PID `90`. Funkcja `pg_blocking_pids` zwraca nie tylko sesje trzymające kolidującą blokadę, ale też te, które czekają na nią wcześniej w kolejce, dlatego przy PID `94` widać `92`, a nie `90`. Numery PID będą u ciebie inne.

Po 4 sekundach Sesja 1 zatwierdza transakcję, `ALTER TABLE` dostaje blokadę, a za nim rusza `SELECT`. W bazie zostaje kolumna `kolor_test`.

## 3. Krok 2 — „Napraw”: bezpieczna migracja z `lock_timeout` i `NOT VALID`

Podczas incydentu najpierw przerwij czekającą migrację (`SELECT pg_cancel_backend(92);`, z numerem z twojego wyniku). Zapytania aplikacji ruszą od razu. `pg_cancel_backend` przerywa tylko bieżące polecenie i zostawia sesję otwartą (całą sesję kończy `pg_terminate_backend`).

Kolejne migracje DDL na często używanej tabeli wykonuj według dwóch zasad:

1. **Ustaw krótki `lock_timeout`** (np. `2s`) z ponowieniem (*retry loop*) w narzędziu migracyjnym — jeśli w ciągu 2 sekund `ALTER TABLE` nie dostanie blokady, zakończy się błędem (`ERROR: canceling statement due to lock timeout`), a **aplikacja poczeka najwyżej te 2 sekundy**. Między próbami zrób przerwę, żeby kolejka zdążyła się rozładować:
   ```sql
   BEGIN;
   SET LOCAL lock_timeout = '2s';
   ALTER TABLE sip.linie ADD COLUMN IF NOT EXISTS kolor_test text;
   COMMIT;
   ```
2. **Więzy `CHECK` i `FOREIGN KEY` dodawaj dwuetapowo (`NOT VALID` → `VALIDATE CONSTRAINT`):** `NOT VALID` pomija sprawdzanie istniejących wierszy, więc silna blokada trwa tylko tyle, ile zapis definicji w katalogu. Nowe i zmieniane wiersze są sprawdzane od razu, a stare sprawdza dopiero `VALIDATE`. Jeśli któryś łamie regułę, `VALIDATE` kończy się błędem i trzeba najpierw poprawić dane.
   - Krok A (krótko, pod `ACCESS EXCLUSIVE`; dla `FOREIGN KEY` pod słabszą `SHARE ROW EXCLUSIVE` na obu tabelach). `SET LOCAL` działa tylko w transakcji, poza nią daje samo ostrzeżenie:
     ```sql
     BEGIN;
     SET LOCAL lock_timeout = '2s';
     ALTER TABLE sip.wykonane_kursy
         ADD CONSTRAINT chk_opoznienie_rozsadne
         CHECK (opoznienie_sec BETWEEN -3600 AND 86400) NOT VALID;
     COMMIT;
     ```
   - Krok B (skanuje całą tabelę w osobnej transakcji, pod blokadą `SHARE UPDATE EXCLUSIVE` — **nie blokuje** `SELECT`/`INSERT`/`UPDATE`/`DELETE`):
     ```sql
     ALTER TABLE sip.wykonane_kursy
         VALIDATE CONSTRAINT chk_opoznienie_rozsadne;
     ```

## Ćwiczenia

1. Dlaczego podczas incydentu z `lock queue` lepiej anulować PID czekającego `ALTER TABLE` (`pg_cancel_backend(92)`) niż przerywać długi raport `SELECT` (`pg_cancel_backend(90)`)?
2. Jaką blokadę bierze `ALTER TABLE ... VALIDATE CONSTRAINT` i dlaczego nie przeszkadza ona aplikacji OLTP?

<details><summary>Rozwiązania referencyjne</summary>

1. Anulowanie `ALTER TABLE` usuwa żądanie `ACCESS EXCLUSIVE` z kolejki, więc wszystkie stojące za nim `SELECT`-y i `UPDATE`-y ruszają od razu, a raport działa dalej (jeśli w tle trwają kolejne długie raporty, przerwanie tylko PID 90 sprawiłoby, że `ALTER TABLE` i tak zablokowałby się na kolejnym raporcie).
2. `VALIDATE CONSTRAINT` bierze blokadę **`SHARE UPDATE EXCLUSIVE`**, która nie koliduje z `ACCESS SHARE` (`SELECT`) oraz `ROW EXCLUSIVE` (`INSERT`, `UPDATE`, `DELETE`). Koliduje natomiast m.in. z `VACUUM`, `ANALYZE` i zmianami schematu tej samej tabeli.

</details>

## Ściągawka

| Mechanizm | Rola w unikaniu zatoru blokad |
|---|---|
| `pg_blocking_pids(pid)` | Wykrycie łańcucha `SELECT -> ALTER TABLE -> ruch aplikacji` |
| `SET LOCAL lock_timeout = '2s'` | Przerywa DDL, zanim aplikacja długo czeka w kolejce blokad |
| `ADD CONSTRAINT ... NOT VALID` | Dodaje regułę dla nowych wierszy bez pełnego skanu pod `ACCESS EXCLUSIVE` |
| `VALIDATE CONSTRAINT` | Sprawdza stare wiersze pod `SHARE UPDATE EXCLUSIVE`, bez blokowania zapisów |

## Podsumowanie

1. Każde `ALTER TABLE` żądające `ACCESS EXCLUSIVE` bez `lock_timeout` może zatrzymać aplikację, jeśli natrafi na jeden długi `SELECT`.
2. Podczas incydentu szukaj w `pg_stat_activity` sesji stojącej na czele kolejki `Lock / relation` i przerwij oczekujący DDL.
3. Sprawdzaj migracje w CI: `lock_timeout` w każdej zmianie DDL, indeksy na istniejących tabelach przez `CONCURRENTLY`, a więzy `CHECK`/`FK` przez `NOT VALID` + `VALIDATE CONSTRAINT`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [5. Lab 1: Wywołanie i wyleczenie *bloatu* pod obciążeniem](05-lab-bloat-i-autovacuum.md) · **Następny moduł:** [7. Lab 3: Awaria lidera, *replication lag* i odtworzenie PITR](07-lab-failover-i-pitr.md) · [Spis treści](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)
