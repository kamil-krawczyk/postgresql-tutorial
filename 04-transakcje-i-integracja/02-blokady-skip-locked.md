---
id: "2"
title: "Blokady, deadlocki i bezpieczne wzorce współbieżne"
difficulty: "advanced"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/01-transakcje-izolacja.md"
---

# 2. Blokady, deadlocki i bezpieczne wzorce współbieżne

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [1. Transakcje, ACID i poziomy izolacji](01-transakcje-izolacja.md)
- **Cele nauki:**
  1. Wdrożyć **optimistic locking (`wersja`)** na tabeli `sip.warianty_trasy`, który chroni przed nadpisaniem cudzej edycji bez trzymania blokad w bazie.
  2. Stosować **`SELECT ... FOR UPDATE`** (pessimistic locking) oraz zbudować kolejkę zadań dla wielu workerów na **`FOR UPDATE SKIP LOCKED`** (`sip.outbox`).
  3. Unikać **deadlocków (`SQLSTATE 40P01`)** dzięki stałej kolejności blokowania wierszy (`ORDER BY id`).

---

W module 1 równoległe zapisy gubiły aktualizację (*Lost Update*). Rozwiązanie zależy od tego, jak długo trwa operacja i kto ją wykonuje. Ten moduł omawia trzy sytuacje: formularza edytowanego przez człowieka przez 3 minuty, krótkiej transakcji w kodzie backendu oraz puli kilku workerów pobierających zadania z kolejki.

Bez żadnej ochrony ostatni zapis po cichu nadpisuje wcześniejsze. Blokada założona na wszelki wypadek i trzymana zbyt długo daje z kolei API, w którym żądania czekają jedno na drugie. Zadania pobierane przez kilka procesów naraz mają jeszcze inny kłopot: bez uzgodnienia wszystkie sięgają po ten sam wiersz. Do tego dochodzi zakleszczenie, gdy dwie transakcje czekają na siebie nawzajem.

Narzędziem bazy jest **blokada**. Każdy `UPDATE` i `DELETE` blokuje zmieniane wiersze do końca swojej transakcji, więc druga transakcja, która chce zmienić ten sam wiersz, czeka. Zwykły `SELECT` nie czeka. Nazwy dwóch podejść mówią, co zakładamy: **optimistic locking** (blokowanie optymistyczne) przyjmuje, że konflikt jest rzadki, i tylko sprawdza przy zapisie, czy nic się nie zmieniło, a **pessimistic locking** (pesymistyczne) blokuje wiersz z góry, zanim cokolwiek zacznie liczyć.

## 1. Optimistic locking (`wersja`) — dla formularzy i REST API (`409 Conflict`)

Gdy dyspozytor A otwiera w przeglądarce formularz edycji wariantu trasy `id = 1` i pracuje nad nim dwie minuty, trzymanie przez ten czas transakcji z blokadą `FOR UPDATE` zajęłoby połączenie i zablokowało wszystkich pozostałych. Nie wiadomo też, czy formularz zostanie kiedykolwiek zapisany.

Zamiast tego w naszej tabeli **`sip.warianty_trasy`** ([`sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql)) mamy kolumnę **`wersja integer NOT NULL DEFAULT 1`** (oraz kolumnę `kierunek`):

1. `GET /api/warianty/1` zwraca formularzowi `{"id": 1, "kierunek": "Lotnisko Chopina", "wersja": 1}` (np. w polu lub nagłówku HTTP `ETag`).
2. Przy zapisie backend wykonuje `UPDATE ... WHERE id = $1 AND wersja = $2`, jednocześnie podbijając `wersja = wersja + 1`.

Dwóch dyspozytorów zapisuje ten sam formularz:

```sql
-- Dyspozytor A klika "Zapisz" pierwszy (wysyłając wersja = 1):
UPDATE sip.warianty_trasy
SET kierunek = 'Lotnisko Chopina (Terminal A)',
    wersja   = wersja + 1
WHERE id = 1 AND wersja = 1
RETURNING id, kierunek, wersja;

-- Sekundę później Dyspozytor B klika "Zapisz" ze starym formularzem (nadal wersja = 1!):
UPDATE sip.warianty_trasy
SET kierunek = 'Lotnisko Chopina (konflikt)',
    wersja   = wersja + 1
WHERE id = 1 AND wersja = 1
RETURNING id, kierunek, wersja;
```

Wynik z PostgreSQL 17:

```text
 id |           kierunek            | wersja
----+-------------------------------+--------
  1 | Lotnisko Chopina (Terminal A) |      2
(1 row)

UPDATE 1
 id | kierunek | wersja
----+----------+--------
(0 rows)

UPDATE 0
```

Warunek `AND wersja = 1` działa także wtedy, gdy oba zapisy trafią do bazy w tej samej chwili. Drugi `UPDATE` czeka na blokadę wiersza, a po `COMMIT` pierwszego sprawdza warunek jeszcze raz na nowej wersji. `wersja` wynosi już `2`, więc żaden wiersz nie pasuje. Nie jest to błąd SQL, dlatego aplikacja **musi** sprawdzić liczbę zmienionych wierszy.

Gdy drugie zapytanie zwraca `0` wierszy (`pgx.ErrNoRows` przy `QueryRow`), handler sprawdza, czy `id = 1` istnieje: jeśli nie, zwraca `404`, a jeśli tak, **`409 Conflict`** (*„Ktoś inny zmodyfikował ten wariant — odśwież dane przed nadpisaniem”*). Ochrona działa pod warunkiem, że każde miejsce zapisujące tę tabelę sprawdza i podbija `wersja`. Użytkownik, który dostał konflikt, nie powinien stracić wpisanych danych: interfejs musi je zachować i pokazać różnice.

## 2. Pessimistic locking (`FOR UPDATE`) i kolejka workerów `SKIP LOCKED`

- **Zwykłe `SELECT ... FOR UPDATE`:** blokuje wskazany wiersz na czas krótkiej transakcji w backendzie (np. odczyt stanu biletu okresowego → walidacja w Go → przedłużenie ważności). Inna transakcja próbująca zrobić `FOR UPDATE` na tym samym bilecie poczeka na `COMMIT`. Jeśli nie zmieniasz klucza, użyj słabszego `FOR NO KEY UPDATE`: `FOR UPDATE` na wierszu linii wstrzymuje też wstawianie wariantów, które wskazują na nią kluczem obcym.
- **`FOR UPDATE SKIP LOCKED` (kolejka w PostgreSQL):** 8 workerów wysyła powiadomienia z tabeli **`sip.outbox`**. Przy zwykłym `FOR UPDATE` siedem z nich czekałoby na te same pierwsze 10 wierszy. Z **`SKIP LOCKED`** każdy worker **pomija wiersze zablokowane przez innych** i bierze następne wolne. Kolejność przetwarzania między workerami nie jest wtedy zachowana.

Zdarzenie wolno oznaczyć jako wysłane dopiero **po** wysłaniu. Gdyby `wyslano_o` ustawić już przy pobraniu, awaria między `COMMIT` a wysyłką zgubiłaby zdarzenie. Z drugiej strony blokady wiersza nie należy trzymać przez całe wywołanie HTTP, bo może ono potrwać kilka sekund. Worker bierze więc paczkę w **dzierżawę** krótką transakcją, wysyła ją poza transakcją, a potem potwierdza:

Pierwsze zapytanie robi wszystko naraz. Część `WITH paczka AS (...)` wybiera do 10 niewysłanych i wolnych zdarzeń i blokuje je, pomijając zajęte. `UPDATE ... FROM paczka` ustawia na nich termin dzierżawy, a `RETURNING` oddaje workerowi ich treść. Wykonane poza `BEGIN` jest osobną, krótką transakcją, która zatwierdza się od razu:

```sql
-- 1. Dzierżawa na minutę:
WITH paczka AS (
    SELECT id
    FROM sip.outbox
    WHERE wyslano_o IS NULL
      AND (zablokowano_do IS NULL OR zablokowano_do < now())
    ORDER BY id
    LIMIT 10
    FOR UPDATE SKIP LOCKED
)
UPDATE sip.outbox o
SET zablokowano_do = now() + interval '1 minute'
FROM paczka
WHERE o.id = paczka.id
RETURNING o.id, o.typ_zdarzenia, o.payload;

-- 2. Worker wysyła zdarzenia poza transakcją.

-- 3. Po udanej wysyłce:
UPDATE sip.outbox SET wyslano_o = now() WHERE id = $1;
```

Jeśli worker zginie przed krokiem 3, dzierżawa wygaśnie po minucie i zdarzenie weźmie ktoś inny. Nic więc nie ginie, ale to samo zdarzenie może zostać wysłane dwa razy (*at-least-once*), dlatego odbiorca musi rozpoznawać powtórki po `outbox.id` (moduł 3).

> **Pułapka (dzierżawa krótsza niż wysyłka):** gdy wysłanie całej paczki trwa dłużej niż minutę, drugi worker zacznie wysyłać te same zdarzenia. Limit czasu jednego wywołania pomnożony przez wielkość paczki musi się zmieścić w dzierżawie; w przeciwnym razie zmniejsz paczkę albo wydłuż dzierżawę.

## 3. Skąd biorą się deadlocki (`SQLSTATE 40P01`) i jak je wyeliminować?

Deadlock powstaje wtedy, gdy:
- **Transakcja 1** blokuje wariant `id = 1`, a chwilę później chce zablokować wariant `id = 2`,
- **Transakcja 2** w tej samej chwili blokuje wariant `id = 2`, a potem prosi o wariant `id = 1`.

Każda czeka na wiersz trzymany przez drugą, więc żadna sama nie skończy. PostgreSQL po chwili (domyślnie `deadlock_timeout = 1s`) wykrywa taki cykl, przerywa jedną z transakcji błędem **`SQLSTATE 40P01`** (`deadlock detected`, w polu `DETAIL` widać, który proces czekał na który) i pozwala drugiej dokończyć pracę.

**Jak zapobiegać deadlockom?** Blokuj wiersze w **stałej kolejności (np. rosnąco po `id`)**. Jeśli obie transakcje proszą najpierw o `id = 1`, a potem o `id = 2`, druga poczeka już na pierwszym wierszu i cykl nie powstanie. To samo dotyczy kolejności tabel. Zwykły `UPDATE ... WHERE id = ANY(...)` nie gwarantuje kolejności blokowania, dlatego najpierw zablokuj wiersze osobnym zapytaniem:

```sql
BEGIN;  -- blokady trwają do końca transakcji

SELECT id, kierunek
FROM sip.warianty_trasy
WHERE id = ANY($1::bigint[])
ORDER BY id ASC
FOR UPDATE;

-- tutaj UPDATE zablokowanych wierszy

COMMIT;
```

Deadlock i tak może się zdarzyć, np. przez klucze obce lub triggery, więc kod powinien umieć ponowić transakcję po `40P01`.

## Ćwiczenia

1. **`FOR UPDATE NOWAIT` vs `SKIP LOCKED`:** dyspozytor uruchamia długie przeliczanie rozkładu linii `175`. Jeśli przelicznik dla tej linii już w tej chwili działa w innym procesie, chcesz **od razu** zwrócić komunikat *„Przeliczanie linii 175 jest już w toku”*, zamiast czekać 30 sekund w kolejce. Jakiej klauzuli blokady (lub *advisory locka*) użyjesz?
2. **Ukryty deadlock przy wielu `INSERT` do dziecka:** dwie transakcje wstawiają naraz po kilka przystanków do `sip.wariant_przystanki`, w kolejności takiej, w jakiej przyszły w JSON-ie klienta. Jeśli ich klucze się pokrywają albo przy okazji aktualizują te same wiersze powiązane, mogą zablokować się nawzajem (same blokady `FOR KEY SHARE` zakładane przez klucz obcy ze sobą nie kolidują). Co zrobić ze slice'em danych w Go przed uruchomieniem wsadowego zapisu w transakcji?

<details><summary>Rozwiązania referencyjne</summary>

1. Użyj **`SELECT id FROM sip.linie WHERE id = $1 FOR UPDATE NOWAIT`** (od razu zwraca błąd `SQLSTATE 55P03` `lock_not_available` z komunikatem `could not obtain lock on row in relation "linie"`, jeśli wiersz jest już zablokowany) albo blokady doradczej (*advisory lock*: blokada na dowolnej liczbie, niezwiązana z wierszem) **`SELECT pg_try_advisory_xact_lock($1)`**, która od razu zwraca `false` bez błędu SQL. Obie blokady trwają do końca transakcji, więc przy długim przeliczaniu transakcja jest otwarta cały czas; lepiej wtedy zapisać stan zadania w tabeli.
2. Posortuj slice w Go po kluczach (`slices.SortFunc(...)`, np. rosnąco po `wariant_id`, a następnie `kolejnosc` / `przystanek_id`) zanim wykonasz wsadowy `INSERT` / `UPDATE` wewnątrz transakcji.

</details>

## Ściągawka

| Sytuacja w aplikacji | Właściwy mechanizm w PostgreSQL |
|---|---|
| Edycja rekordu przez człowieka w UI / REST API | **Optimistic locking**: `WHERE id = $1 AND wersja = $2` → `0 rows` = `409 Conflict` |
| Krótka modyfikacja stanu konta/biletu w 1 transakcji | **Pessimistic locking**: `SELECT ... FOR UPDATE` |
| Odrzucenie żądania od razu, gdy zasób jest zajęty | `FOR UPDATE NOWAIT` (`55P03`) lub `pg_try_advisory_xact_lock(klucz)` |
| Pula równoległych workerów czytająca tabelę zadań | `ORDER BY id LIMIT N FOR UPDATE SKIP LOCKED` + dzierżawa `zablokowano_do` |
| Aktualizacja kilku wierszy w jednej transakcji | Sortuj identyfikatory `ORDER BY id ASC` (ochrona przed deadlockiem `40P01`) |

## Podsumowanie

1. Stosuj wersjonowanie optymistyczne (`wersja = wersja + 1`) dla operacji inicjowanych z formularzy użytkowników, a krótkie `SELECT ... FOR UPDATE` dla współbieżnych modyfikacji po stronie serwera.
2. `FOR UPDATE SKIP LOCKED` z indeksem częściowym `WHERE wyslano_o IS NULL` daje kolejkę zadań w PostgreSQL bez osobnego brokera. Oznaczaj zdarzenie jako wysłane dopiero po wysłaniu, a do tego czasu trzymaj je w dzierżawie.
3. Blokuj wiele rekordów w stałej kolejności (`ORDER BY id`), aby ograniczyć ryzyko deadlocków.

<!-- nawigacja -->

---

**Poprzedni moduł:** [1. Transakcje, ACID i poziomy izolacji](01-transakcje-izolacja.md) · **Następny moduł:** [3. Zdarzenia z bazy: `LISTEN`/`NOTIFY` i Outbox](03-listen-notify-outbox.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
