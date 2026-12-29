---
id: "6"
title: "Indeksy z perspektywy programisty"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/05-wyszukiwanie-paginacja.md"
---

# 6. Indeksy z perspektywy programisty

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [5. Wyszukiwanie tekstowe i paginacja `keyset`](05-wyszukiwanie-paginacja.md)
- **Cele nauki:**
  1. Układać kolejność kolumn w złożonym indeksie **B-Tree** (*zasada równość przed zakresem i sortowaniem*).
  2. Obniżać rozmiar indeksów i koszt zapisów za pomocą **indeksów częściowych (`WHERE`)**, **pokrywających (`INCLUDE`)** oraz małych indeksów blokowych **`BRIN`**.
  3. Wybierać między `B-Tree`, `GIN`, `GiST` i `BRIN`.

---

Bez indeksu baza, żeby znaleźć kursy jednej linii, musi przeczytać całą tabelę. **Indeks** to dodatkowa struktura, która prowadzi od wartości kolumny do miejsca wiersza. Domyślny `B-Tree` przechowuje wartości posortowane w drzewie, więc odnalezienie jednej z milionów wymaga odczytania kilku **stron** (bloków po 8 kB, w których PostgreSQL trzyma dane), a sąsiednie wartości leżą obok siebie.

Indeks przyspiesza jednak wybrane odczyty kosztem każdego zapisu. To osobna struktura na dysku i w pamięci: przy **każdym `INSERT`** PostgreSQL dopisuje do niej wpis, a po usuniętych wierszach sprząta w niej `VACUUM`. Zmiana indeksowanej kolumny (poza indeksami `BRIN`) wyklucza też tańszą odmianę `UPDATE` (*HOT*), która nie rusza indeksów. Dlatego indeksy dobiera się do zapytań, które aplikacja rzeczywiście wykonuje.

Typowy przebieg wygląda tak: endpoint przez pół roku działa dobrze, potem zwalnia razem z rosnącą tabelą, więc ktoś dodaje indeks na każdej kolumnie, która pojawia się w `WHERE`. Część z nich nigdy się nie przyda, a wszystkie spowalniają zapisy. W module ustalisz kolejność kolumn na pomiarze z milionem wierszy, dopasujesz indeksy częściowe i pokrywające do tego, co naprawdę czytasz, poznasz `BRIN` dla telemetrii i dostaniesz mapę pozostałych rodzin indeksów.

## 1. Złota zasada kolejności kolumn w złożonym indeksie `B-Tree`

Załóżmy, że często wywoływany endpoint wykonuje zapytanie:

```sql
SELECT id, pojazd_nr, opoznienie_sec
FROM sip.wykonane_kursy
WHERE linia_id = $1
  AND odjazd_o >= $2 AND odjazd_o < $3
ORDER BY odjazd_o DESC;
```

Która kolejność kolumn w indeksie B-Tree jest właściwa: `(odjazd_o, linia_id)` czy **`(linia_id, odjazd_o)`**?

**`(linia_id, odjazd_o)`**. Indeks działa jak lista osób posortowana po nazwisku, a w obrębie nazwiska po dacie urodzenia: łatwo znaleźć wszystkich Nowaków z danego roku, ale wszystkich urodzonych w danym roku już nie.

Różnicę widać w pomiarze. Skrypt tworzy tabelę z milionem odjazdów 100 linii, zakłada najpierw indeks w złej kolejności, a potem w dobrej i dwa razy pokazuje plan tego samego zapytania. `EXPLAIN (ANALYZE, BUFFERS)` wykonuje zapytanie i podaje czas oraz liczbę przeczytanych stron (szczegóły w module 7):

```sql
CREATE TABLE sip.test_kursy (
    id             bigint GENERATED ALWAYS AS IDENTITY,
    linia_id       int,
    odjazd_o       timestamptz,
    pojazd_nr      text,
    opoznienie_sec int
);
-- milion odjazdów co 10 sekund, rozłożonych na 100 linii
INSERT INTO sip.test_kursy (linia_id, odjazd_o, pojazd_nr, opoznienie_sec)
SELECT g % 100, timestamptz '2026-01-01 00:00+00' + g * interval '10 seconds',
       'BUS-' || g % 500, g % 300
FROM generate_series(1, 1000000) AS g;

CREATE INDEX idx_test_czas_linia ON sip.test_kursy (odjazd_o, linia_id);
VACUUM ANALYZE sip.test_kursy;

EXPLAIN (ANALYZE, BUFFERS)
SELECT id, pojazd_nr, opoznienie_sec FROM sip.test_kursy
WHERE linia_id = 17 AND odjazd_o >= '2026-02-01' AND odjazd_o < '2026-03-01'
ORDER BY odjazd_o DESC;

CREATE INDEX idx_test_linia_czas ON sip.test_kursy (linia_id, odjazd_o);

EXPLAIN (ANALYZE, BUFFERS)
SELECT id, pojazd_nr, opoznienie_sec FROM sip.test_kursy
WHERE linia_id = 17 AND odjazd_o >= '2026-02-01' AND odjazd_o < '2026-03-01'
ORDER BY odjazd_o DESC;

DROP TABLE sip.test_kursy;
```

Oba zapytania zwracają te same 2419 wierszy:

| Indeks użyty przez planer | Przeczytane strony | Przykładowy czas |
|---|---|---|
| `(odjazd_o, linia_id)` | 3873, bo przejrzał odjazdy wszystkich 100 linii z lutego | 9,5 ms |
| `(linia_id, odjazd_o)` | 2028, w tym tylko 12 stron indeksu | 1,6 ms |

Pozostałe 2016 stron w drugim przypadku to sama tabela: wiersze jednej linii są w niej rozrzucone między wierszami innych.

1. **Kolumny sprawdzane na równość (`=`) idą na początek** (`linia_id = $1`) — zawężają wyszukiwanie do jednego ciągłego fragmentu indeksu, w którym wpisy są już posortowane po drugiej kolumnie.
2. **Kolumna zakresowa (`>=`, `<`, `BETWEEN`) lub `ORDER BY` idzie po kolumnach równościowych** (`odjazd_o`) — baza przechodzi do zakresu czasu dla linii `175` i może czytać wpisy od końca, bez kroku `Sort`. Planer nie musi z tej możliwości skorzystać: gdy zapytanie zwraca tysiące wierszy rozrzuconych po tabeli, jak w pomiarze wyżej, bywa taniej zebrać ich adresy z indeksu, przeczytać strony w kolejności fizycznej (`Bitmap Heap Scan`) i posortować wynik. Przy `LIMIT 10` wybierze czytanie w kolejności indeksu, bo może przerwać po dziesiątym wierszu. W naszym schemacie taki indeks na `sip.wykonane_kursy` już istnieje.

Przy indeksie `(odjazd_o, linia_id)` baza przegląda w podanym przedziale odjazdy *wszystkich linii* i odrzuca te, które nie należą do `175`. (PostgreSQL 18 potrafi pominąć brakującą pierwszą kolumnę, tzw. *skip scan*, ale opłaca się to tylko przy niewielu różnych wartościach tej kolumny).

## 2. Trzy techniki odchudzania i przyspieszania indeksów

### 1. Indeks częściowy (*Partial Index* — z klauzulą `WHERE`)
W tabeli `sip.outbox` prawie wszystkie wiersze to już wysłane zdarzenia (`wyslano_o IS NOT NULL`), a worker Go (proces działający w tle, który te zdarzenia wysyła) co sekundę pyta **tylko** o `WHERE wyslano_o IS NULL`. Podobnie tablica odjazdów pyta tylko o `WHERE aktywny = true` w `sip.komunikaty`. Indeks częściowy obejmuje wyłącznie wiersze spełniające jego warunek, więc nie przechowuje historii, o którą nikt przez niego nie pyta (ten dla `outbox` jest już w naszym schemacie):

```sql
CREATE INDEX idx_outbox_oczekujace
    ON sip.outbox (id)
    WHERE wyslano_o IS NULL;
```

Rozmiar takiego indeksu zależy od liczby oczekujących zdarzeń, a nie od całej historii. *(Planer użyje go tylko wtedy, gdy z warunku zapytania wynika warunek indeksu. Jeśli wartość jest parametrem, np. `aktywny = $1`, planer nie wie, czy będzie nią `true`, i przy planie wspólnym dla wszystkich parametrów indeks pominie).*

### 2. Indeks pokrywający (*Covering Index* — z klauzulą `INCLUDE`)
Zwykły `Index Scan` znajduje w drzewie B-Tree adres wiersza (`TID`), po czym musi jeszcze sięgnąć do głównej tabeli (*heap*), żeby odczytać pozostałe kolumny z `SELECT`. Przy zapytaniu wykonywanym tysiące razy na minutę, jak tabliczka przystankowa, to drugie sięgnięcie bywa większością kosztu:

```sql
SELECT kurs_id, odjazd
FROM sip.czasy_przystankow
WHERE przystanek_id = $1
ORDER BY odjazd;
```

Kolumny dopisane w `INCLUDE` są przechowywane w liściach indeksu (jego najniższym poziomie), ale nie wpływają na sortowanie. Tutaj `przystanek_id` służy do wyszukania, `odjazd` do kolejności, a `kurs_id` jest tylko dowożony, żeby nie trzeba było po niego iść do tabeli:

```sql
CREATE INDEX idx_czasy_przystankow_tabliczka
    ON sip.czasy_przystankow (przystanek_id, odjazd)
    INCLUDE (kurs_id);
```

PostgreSQL może wtedy wykonać **`Index Only Scan`**, czyli odczytać wszystko z indeksu. Do tabeli zagląda tylko dla stron, których *visibility map* nie oznacza jako widoczne dla wszystkich. Mapę uzupełnia `VACUUM`, więc w często zmienianej tabeli zysk jest mniejszy. Każda kolumna w `INCLUDE` powiększa indeks, a jej zmiana wyklucza *HOT*.

### 3. Indeks blokowy `BRIN` (*Block Range Index*) — tajna broń dla telemetrii GPS
Do tabeli `sip.pozycje_pojazdow` nowe pomiary trafiają **w kolejności czasu**. Indeks B-Tree na `zarejestrowano_o` zajmuje przy 100 milionach wierszy ok. **2 GB** (dla 1 mln wierszy zmierzyliśmy 21 MB). Indeks **`BRIN`** nie przechowuje wpisu dla każdego wiersza. Zapisuje tylko `min(zarejestrowano_o)` i `max(zarejestrowano_o)` dla kolejnych grup stron (domyślnie co 128 stron = 1 MB tabeli), jak etykiety „od–do” na segregatorach z fakturami:

```sql
CREATE INDEX idx_pozycje_ts_brin
    ON sip.pozycje_pojazdow USING brin (zarejestrowano_o);
```

Zapytanie o przedział czasu pomija grupy, których zakres się z nim nie pokrywa, a pozostałe czyta w całości i filtruje. `BRIN` jest więc wolniejszy od B-Tree przy pojedynczych wierszach, ale wielokrotnie mniejszy: na kolumnie czasu w tabeli z milionem wierszy zajął 24 kB wobec 21 MB indeksu `B-Tree`. Moduł 7 pokazuje, co `BRIN` daje w planie zapytania na 100 tys. wierszy.

> **Pułapka (kiedy `BRIN` jest bezużyteczny):** `BRIN` pomaga tylko wtedy, gdy fizyczna kolejność zapisu wierszy na dysku jest silnie skorelowana z wartością kolumny (np. rosnący czas `zarejestrowano_o` w tabeli *append-only*). Na losowym `pojazd_id` każdy blok 128 stron zawierałby pojazdy od `1` do `500` (`min=1, max=500`), więc `BRIN` nie pominąłby niczego. Podobnie dzieje się z czasem, gdy usunięte wiersze zwolnią miejsce i trafią tam nowe dane. Zgodność kolejności pokazuje kolumna `correlation` w `pg_stats`: wartość bliska `1` lub `-1` oznacza, że wiersze leżą na dysku w kolejności tej kolumny, a bliska `0`, że są wymieszane (`SELECT attname, correlation FROM pg_stats WHERE tablename = 'pozycje_pojazdow';` po `ANALYZE`).

## 3. Mapa wyboru rodziny indeksu w PostgreSQL

`B-Tree` wymaga, żeby wartości dało się ułożyć w kolejności. Nie ma jednej sensownej kolejności dla dokumentów `JSONB` ani punktów na mapie, dlatego PostgreSQL ma inne rodziny indeksów. `GIN` rozkłada wartość na elementy (klucze, słowa, trójgramy) i dla każdego pamięta listę wierszy. `GiST` buduje drzewo, którego węzły opisują obszar lub przedział obejmujący wszystko poniżej, więc może pominąć całe gałęzie przy pytaniu „co się z tym pokrywa” lub „co jest najbliżej”. `BRIN` to opisane wyżej streszczenia grup stron.

| Typ indeksu | Kiedy wybrać w aplikacji |
|---|---|
| **`B-Tree`** (domyślny) | `=`, `<`, `<=`, `>`, `>=`, `BETWEEN`, `IN` / `= ANY`, `ORDER BY`; prefiks `LIKE 'CENTR%'` tylko z klasą `text_pattern_ops` lub porządkiem `C` |
| **Partial `B-Tree` (`WHERE ...`)** | Filtrujesz stale mały podzbiór wierszy (`wyslano_o IS NULL`, `aktywny = true`) |
| **Covering `B-Tree` (`INCLUDE`)** | Często wykonywany odczyt kilku kolumn (`Index Only Scan`) |
| **`GIN`** | Wartości wieloelementowe: `JSONB` (`@>`), tablice (`&&`, `@>`), trójgramy `pg_trgm`, `tsvector` |
| **`GiST`** | Geometria/geografia **PostGIS** (`ST_DWithin`, `<->`), zakresy `daterange` i więzy `EXCLUDE` |
| **`BRIN`** | Bardzo duże tabele *append-only* uporządkowane fizycznie po czasie (`timestamptz`) |

## Ćwiczenia

1. **Projekt indeksu złożonego:** zaprojektuj indeks B-Tree dla zapytania:
   `SELECT id, tresc FROM sip.komunikaty WHERE linia_id = $1 AND aktywny = true ORDER BY utworzono_o DESC LIMIT 10;`
   (w tabeli 95% rekordów to archiwalne komunikaty z `aktywny = false`).
2. **Nieużywane indeksy:** jak w produkcyjnej bazie PostgreSQL sprawdzić przed usunięciem indeksu, czy w ciągu ostatnich tygodni planer z niego korzystał?

<details><summary>Rozwiązania referencyjne</summary>

1. Łączymy indeks częściowy (`WHERE aktywny = true` pomija 95% wierszy archiwalnych) ze złożonym porządkiem `(linia_id, utworzono_o DESC)`:
   ```sql
   CREATE INDEX idx_komunikaty_aktywne_linia_ts
       ON sip.komunikaty (linia_id, utworzono_o DESC)
       WHERE aktywny = true;
   ```
2. Sprawdzasz widok statystyk **`pg_stat_user_indexes`** (kolumna `idx_scan` pokazuje liczbę skanowań indeksu od ostatniego resetu statystyk — pamiętając, by nie usunąć indeksów pilnujących więzów `UNIQUE` / `PRIMARY KEY` / `EXCLUDE` ani indeksów na `FOREIGN KEY` używanych przy rzadkim `DELETE` rodzica):
   ```sql
   SELECT indexrelname, idx_scan, pg_size_pretty(pg_relation_size(indexrelid)) AS rozmiar
   FROM pg_stat_user_indexes
   WHERE schemaname = 'sip'
   ORDER BY idx_scan ASC;
   ```

   Statystyki są osobne na każdym serwerze: indeks nieużywany na serwerze głównym może obsługiwać raporty na replice. W działającym systemie indeksy zakładaj i usuwaj z `CONCURRENTLY`, żeby nie blokować zapisów. Po nieudanym `CREATE INDEX CONCURRENTLY` zostaje indeks `INVALID`, który trzeba usunąć ręcznie.

</details>

## Ściągawka

| Zasada / mechanizm | Wzorzec SQL w PostgreSQL | Cel praktyczny |
|---|---|---|
| Kolejność w `B-Tree` | `(kolumna_rownosci, kolumna_zakresu_lub_order_by)` | Uniknięcie skanowania szerokiego przedziału i kroku `Sort` |
| Indeks częściowy | `CREATE INDEX ... ON t (kol) WHERE aktywny = true` | Pominięcie rekordów archiwalnych, mniejszy indeks i tańszy zapis |
| Indeks pokrywający | `CREATE INDEX ... ON t (klucz) INCLUDE (ladunek)` | Szybki `Index Only Scan` bez sięgania do stron głównej tabeli (*heap*) |
| Diagnostyka użycia | `pg_stat_user_indexes` (`idx_scan`) | Wyszukiwanie nieużywanych indeksów spowalniających `INSERT`/`UPDATE` |

## Podsumowanie

1. W indeksach złożonych B-Tree ustawiaj kolumny filtrów równościowych (`=`) przed kolumnami zakresowymi (`>`, `<`) i `ORDER BY`.
2. Używaj indeksów częściowych (`WHERE ...`) dla kolejek i aktywnych rekordów: są mniejsze i tańsze w utrzymaniu.
3. Sięgaj po `GIN` do `JSONB`/`pg_trgm`, `GiST` do zakresów i PostGIS, a `BRIN` do dużych tabel dopisywanych w kolejności czasu.

<!-- nawigacja -->

---

**Poprzedni moduł:** [5. Wyszukiwanie tekstowe i paginacja `keyset`](05-wyszukiwanie-paginacja.md) · **Następny moduł:** [7. Czytanie `EXPLAIN (ANALYZE, BUFFERS)` bez bólu](07-explain-analyze.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
