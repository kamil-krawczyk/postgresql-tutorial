---
id: "2"
title: "Funkcje oknowe (Window Functions)"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/01-cte-rekurencja.md"
---

# 2. Funkcje oknowe (Window Functions)

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [1. Podzapytania, CTE (`WITH`) i zapytania rekurencyjne](01-cte-rekurencja.md)
- **Cele nauki:**
  1. Zrozumieć różnicę między `GROUP BY` (zwija grupę do jednego wiersza) a **`OVER (PARTITION BY ... ORDER BY ...)`** (zachowuje wszystkie wiersze i widzi ich sąsiedztwo).
  2. Obliczać odstępy między kolejnymi przystankami kursu nocnego funkcją **`lag()`** na tabeli `sip.czasy_przystankow`.
  3. Wyciągać najnowszą pozycję GPS każdego pojazdu z `sip.pozycje_pojazdow` przez **`row_number()`** oraz porównać ją z charakterystycznym dla PostgreSQL **`DISTINCT ON`**.

---

Funkcje oknowe (`OVER (...)`) obliczają wartość dla wiersza na podstawie wierszy z nim sąsiadujących: poprzedniego, następnego albo całej grupy. Bez nich różnicę między kolejnymi przystankami trzeba liczyć w aplikacji ze zmienną `poprzedniWiersz` albo złączać tabelę samą ze sobą.

Takie pytania są w aplikacji codziennością: ile minut minęło od poprzedniego przystanku, która próbka GPS pojazdu jest najnowsza, ile narosło od początku dnia. Trzy sekcje modułu odpowiadają właśnie na nie. Policzysz czasy odcinków kursu nocnego, wybierzesz ostatnią pozycję każdego pojazdu i zbudujesz sumę narastającą, która przy powtórzonych wartościach potrafi dać inny wynik, niż się spodziewasz.

**Okno** to zestaw wierszy, na które funkcja patrzy, licząc wartość dla bieżącego wiersza. Opisuje je klauzula `OVER (...)`: `PARTITION BY` dzieli wiersze na niezależne grupy (partycje), a `ORDER BY` ustala w nich kolejność. Różnicę wobec `GROUP BY` najłatwiej zobaczyć na średnim opóźnieniu linii. `GROUP BY` zwróciłby trzy wiersze, po jednym na linię. Wersja z oknem zostawia wszystkie sześć kursów i przy każdym dopisuje średnią jego linii:

```sql
SELECT linia_id, pojazd_nr, opoznienie_sec,
       round(avg(opoznienie_sec) OVER (PARTITION BY linia_id)) AS srednia_linii
FROM sip.wykonane_kursy
ORDER BY linia_id, odjazd_o;
```

Dzięki temu w jednym zapytaniu porównasz pojedynczy kurs ze średnią, czego samo grupowanie nie potrafi.

## 1. Jak to działa: `lag()` i `sum() OVER` na kursie nocnym `N32`

Przykładem jest nocny kurs `N32-2350` (`kurs_id = 1` w [`sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql)). Chcemy wypisać każdy przystanek kursu, a obok niego czas od odjazdu z poprzedniego przystanku.

Funkcja `lag(cp.odjazd) OVER (PARTITION BY cp.kurs_id ORDER BY cp.kolejnosc)` dzieli dane na partycje według `kurs_id`, układa przystanki po `kolejnosc` i zagląda o 1 wiersz wstecz:

```sql
SELECT
    cp.kolejnosc,
    p.nazwa AS przystanek,
    cp.odjazd,
    cp.odjazd - lag(cp.odjazd) OVER (
        PARTITION BY cp.kurs_id ORDER BY cp.kolejnosc
    ) AS czas_odcinka
FROM sip.czasy_przystankow cp
JOIN sip.przystanki p ON p.id = cp.przystanek_id
WHERE cp.kurs_id = 1
ORDER BY cp.kolejnosc;
```

Wynik z PostgreSQL 17:

```text
 kolejnosc |    przystanek     |  odjazd  | czas_odcinka
-----------+-------------------+----------+--------------
         1 | Dworzec Centralny | 23:50:00 |
         2 | Plac Narutowicza  | 24:02:00 | 00:12:00
         3 | Rondo Unii        | 24:17:00 | 00:15:00
         4 | Lotnisko Chopina  | 24:35:00 | 00:18:00
(4 rows)
```

W wyniku zostały wszystkie 4 wiersze (`GROUP BY` zwinąłby je w jeden), a odejmowanie `INTERVAL '24:02:00' - INTERVAL '23:50:00'` daje `00:12:00` także przez północ. Różnica między odjazdami obejmuje postój na przystanku. Sam czas jazdy to `cp.przyjazd - lag(cp.odjazd)`, czyli dla drugiego przystanku `00:11:00`. Pierwszy przystanek nie ma poprzednika w oknie, więc `lag` zwraca dla niego `NULL` (można podać wartość domyślną jako trzeci argument: `lag(cp.odjazd, 1, cp.odjazd)` → wtedy dla pierwszego przystanku różnica wyniesie `00:00:00`).

## 2. Najnowsza pozycja GPS każdego pojazdu: `ROW_NUMBER()` oraz `DISTINCT ON`

W tabeli `sip.pozycje_pojazdow` każdy autobus dopisuje nową próbkę GPS co 10 sekund. Mapa dyspozytora potrzebuje **jednego, najnowszego rekordu dla każdego `pojazd_id`**. To częsty kształt pytania („ostatni status każdego zamówienia”, „najnowsza cena każdego produktu”), a zwykłe `max(zarejestrowano_o)` z `GROUP BY` nie wystarczy, bo zwróci sam czas, bez pozostałych kolumn tego wiersza.

Wzorzec przenośny między bazami używa funkcji **`row_number()`**: numeruje ona próbki każdego pojazdu od najnowszej (`ORDER BY zarejestrowano_o DESC`), a zewnętrzne zapytanie zostawia tylko `rn = 1`:

```sql
WITH ranking AS (
    SELECT
        pojazd_id,
        linia_id,
        opoznienie_sec,
        zarejestrowano_o,
        row_number() OVER (
            PARTITION BY pojazd_id
            ORDER BY zarejestrowano_o DESC
        ) AS rn
    FROM sip.pozycje_pojazdow
    WHERE zarejestrowano_o >= TIMESTAMPTZ '2026-12-19 08:00:00+00'
)
SELECT pojazd_id, linia_id, opoznienie_sec, zarejestrowano_o
FROM ranking
WHERE rn = 1
ORDER BY pojazd_id;
```

Wynik z PostgreSQL 17 (dla `pojazd_id = 101` wybrano nowszy pomiar z `08:29:30` zamiast starszego z `08:25:00`):

```text
 pojazd_id | linia_id | opoznienie_sec |    zarejestrowano_o
-----------+----------+----------------+------------------------
       101 |        1 |             60 | 2026-12-19 08:29:30+00
       205 |        2 |            410 | 2026-12-19 08:28:00+00
(2 rows)
```

> **W produkcji (`DISTINCT ON` w PostgreSQL):** gdy potrzebujesz wyłącznie **pierwszego** wiersza na grupę (`rn = 1`), PostgreSQL ma krótsze rozszerzenie **`SELECT DISTINCT ON (pojazd_id) ... ORDER BY pojazd_id, zarejestrowano_o DESC`**. `row_number()` jest potrzebne, gdy chcesz pobrać np. **3 ostatnie** próbki każdego pojazdu (`WHERE rn <= 3`). Obie wersje czytają wszystkie próbki z podanego okresu, żeby zwrócić po jednej na pojazd. Gdy mapa odświeża się co kilka sekund, taniej utrzymywać osobną tabelę z ostatnią pozycją, aktualizowaną przez `ON CONFLICT (pojazd_id) DO UPDATE`.

Zapis z `DISTINCT ON` wygląda tak. Zostaje pierwszy wiersz z każdej grupy o tym samym `pojazd_id`, a o tym, który jest pierwszy, decyduje `ORDER BY`. Jego początek musi zgadzać się z wyrażeniami w `DISTINCT ON`:

```sql
SELECT DISTINCT ON (pojazd_id) pojazd_id, linia_id, opoznienie_sec, zarejestrowano_o
FROM sip.pozycje_pojazdow
ORDER BY pojazd_id, zarejestrowano_o DESC;
```

> **Pułapka (filtrowanie funkcji oknowej bezpośrednio w `WHERE`):** nie zadziała `SELECT ..., row_number() OVER (...) AS rn FROM ... WHERE rn = 1`, ponieważ w logicznej kolejności wykonania SQL klauzula `WHERE` uruchamia się **przed** wyliczeniem funkcji oknowych. Umieść zapytanie z `OVER (...)` w CTE `WITH ranking AS (...)` i filtruj `WHERE rn = 1` w zapytaniu zewnętrznym.

## 3. Agregat z `ORDER BY` i ramka okna

Gdy w `OVER` jest `ORDER BY`, agregat taki jak `sum` nie liczy już całej partycji, tylko **ramkę**: domyślnie od początku partycji do bieżącego wiersza. Daje to sumę narastającą. Domyślna ramka ma jedną cechę, która zaskakuje: wiersze o tej samej wartości `ORDER BY` są traktowane jako równorzędne i wchodzą do ramki razem. Poniższe zapytanie liczy sumę dwa razy, z ramką domyślną i z ramką opartą na wierszach (`ROWS`):

```sql
SELECT x,
       sum(x) OVER (ORDER BY x) AS domyslnie,
       sum(x) OVER (ORDER BY x ROWS UNBOUNDED PRECEDING) AS wierszami
FROM (VALUES (1), (2), (2), (3)) AS v(x);
```

```text
 x | domyslnie | wierszami
---+-----------+-----------
 1 |         1 |         1
 2 |         5 |         3
 2 |         5 |         5
 3 |         8 |         8
(4 rows)
```

Przy sumach narastających w raportach finansowych wybierz świadomie: albo `ROWS`, albo `ORDER BY` po kolumnach, które razem są unikalne (np. `odjazd_o, id`).

## Ćwiczenia

1. **`ROW_NUMBER` vs `RANK` vs `DENSE_RANK`:** na linii `175` trzy kursy uzyskały największe opóźnienia: `420 s`, `420 s` (remis) oraz `300 s`. Jakie numery przypiszą im odpowiednio `row_number()`, `rank()` i `dense_rank()` przy `ORDER BY opoznienie_sec DESC`?
2. **Czas oczekiwania na kolejny autobus (`lead`):** używając funkcji `lead()`, napisz zapytanie na `sip.wykonane_kursy`, które dla każdego odjazdu linii `linia_id = 1` policzy rzeczywisty odstęp czasu (*headway*) do **następnego** autobusu tej samej linii.

<details><summary>Rozwiązania referencyjne</summary>

1. - `row_number()`: `1, 2, 3` (numery się nie powtarzają, a remis jest rozstrzygany dowolnie, jeśli nie podasz drugiej kolumny w `ORDER BY`, np. `id`),
   - `rank()`: `1, 1, 3` (remis dostaje `1`, a po dwóch pierwszych miejscach następne jest `3`, jak w klasyfikacji sportowej),
   - `dense_rank()`: `1, 1, 2` (remis dostaje `1`, bez luki w numeracji kolejnych progów).
2. Sięgamy o 1 wiersz w przód w ramach tej samej linii:
   ```sql
   SELECT
       pojazd_nr,
       odjazd_o,
       lead(odjazd_o) OVER (PARTITION BY linia_id ORDER BY odjazd_o) - odjazd_o AS odstep_do_nastepnego
   FROM sip.wykonane_kursy
   WHERE linia_id = 1
   ORDER BY odjazd_o;
   ```

</details>

## Ściągawka

| Funkcja oknowa | Do czego służy |
|---|---|
| `lag(kol, 1)` / `lead(kol, 1)` | Wartość z poprzedniego / następnego wiersza w tym samym oknie |
| `row_number() OVER (...)` | Unikalny numer kolejny `1..N` w grupie (np. $K$ pierwszych wierszy każdej grupy) |
| `rank()` / `dense_rank()` | Miejsce w rankingu z obsługą remisów (z przeskokiem / bez przeskoku) |
| `sum(x) OVER (PARTITION BY ... ORDER BY ...)` | Suma narastająca (*running total*) od początku partycji do bieżącego wiersza (wiersze o równej wartości `ORDER BY` wchodzą razem, chyba że podasz `ROWS`) |
| `avg(x) OVER (ORDER BY ts ROWS BETWEEN 4 PRECEDING AND CURRENT ROW)` | Średnia krocząca z 5 ostatnich pomiarów |

## Podsumowanie

1. Funkcje oknowe (`OVER (...)`) liczą wartość z sąsiednich wierszy tej samej partycji i nie zmniejszają liczby zwracanych wierszy.
2. `lag` i `lead` zastępują złączenie tabeli z samą sobą przy liczeniu czasów odcinkowych i odstępów między kursami.
3. Wynik funkcji oknowej filtruj w zewnętrznym zapytaniu, bo `WHERE` wykonuje się przed funkcjami oknowymi.

<!-- nawigacja -->

---

**Poprzedni moduł:** [1. Podzapytania, CTE (`WITH`) i zapytania rekurencyjne](01-cte-rekurencja.md) · **Następny moduł:** [3. Praca z `JSONB`, tablicami i payloadami API](03-jsonb-tablice.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
