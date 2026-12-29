---
id: "7"
title: "Czytanie EXPLAIN (ANALYZE, BUFFERS) bez bólu"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/06-indeksy.md"
---

# 7. Czytanie `EXPLAIN (ANALYZE, BUFFERS)` bez bólu

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [6. Indeksy z perspektywy programisty](06-indeksy.md)
- **Cele nauki:**
  1. Uruchamiać **`EXPLAIN (ANALYZE, BUFFERS)`** i czytać drzewo planu od najbardziej wciętych węzłów w górę.
  2. Rozumieć cztery sygnały ostrzegawcze: rozjazd estymacji `rows`, wysokie `Rows Removed by Filter`, licznik stron **`Buffers: shared hit / read`** oraz `temp read/written`.
  3. Zobaczyć na przykładzie **100 000 pozycji GPS** w `sip.pozycje_pojazdow`, jak współpracują *partition pruning* oraz 24-kilobajtowy indeks **`BRIN`**.

---

SQL mówi, jaki wynik chcesz, a sposób wykonania wybiera **planer**. `EXPLAIN` pokazuje jego decyzję: drzewo operacji, z których każda przekazuje wiersze do tej nad nią. Bez planu optymalizacja jest zgadywaniem, tak jak poprawianie wydajności programu bez profilera.

Planer nie wykonuje wariantów na próbę. Dla każdego możliwego sposobu szacuje koszt na podstawie **statystyk** o tabelach: liczby wierszy, najczęstszych wartości i rozkładu pozostałych. Statystyki zbiera polecenie `ANALYZE`, uruchamiane też automatycznie przez `autovacuum`. Gdy są nieaktualne, planer liczy poprawnie, ale z błędnych danych.

Typowa sytuacja: endpoint, który jeszcze miesiąc temu odpowiadał od razu, teraz potrzebuje trzech sekund. Można dołożyć indeks na próbę albo zwiększyć serwer i sprawdzić, czy pomogło. Plan wykonania pozwala zamiast tego zobaczyć, gdzie ten czas idzie: ile stron baza przeczytała, ile wierszy odrzuciła i jak bardzo planer pomylił się co do ich liczby. W module nauczysz się czytać drzewo planu i przejdziesz przez eksperyment na 100 tys. pozycji GPS, czyli ten sam odczyt przed założeniem indeksu `BRIN` i po nim.

## 1. Jak czytać plan i dlaczego `BUFFERS` jest ważniejsze niż sam czas?

- Samo `EXPLAIN SELECT ...` pokazuje **szacunki planera** na podstawie statystyk i nie wykonuje zapytania. `cost` to umowna jednostka służąca do porównywania planów, a nie czas.
- Dopiero **`EXPLAIN (ANALYZE, BUFFERS) SELECT ...`** wykonuje zapytanie i podaje obok szacunków (`cost=... rows=...`) wartości zmierzone (`actual time=... rows=... loops=...`) oraz liczbę dotkniętych 8-kilobajtowych stron danych (`Buffers`). (Od PostgreSQL 18 `EXPLAIN ANALYZE` pokazuje `Buffers` także bez opcji `BUFFERS`, a liczby wierszy podaje z częścią ułamkową).

> **Pułapka (`EXPLAIN ANALYZE` modyfikuje dane):** dla `UPDATE` i `DELETE` `EXPLAIN ANALYZE` **usunie lub zmieni wiersze**. Wykonuj je w transakcji, którą wycofasz (blokady wierszy trzyma ona do `ROLLBACK`, a zużyte numery sekwencji nie wracają):
> ```sql
> BEGIN;
> EXPLAIN (ANALYZE, BUFFERS) DELETE FROM sip.komunikaty WHERE aktywny = false;
> ROLLBACK;
> ```

Węzły, które zobaczysz najczęściej, to sposoby czytania tabeli i sposoby łączenia dwóch zbiorów wierszy:

| Węzeł | Co robi | Kiedy jest tani |
|---|---|---|
| `Seq Scan` | czyta całą tabelę strona po stronie | mała tabela albo zapytanie o dużą część wierszy |
| `Index Scan` | szuka w indeksie i po każdy wiersz idzie do tabeli | niewiele wierszy albo odczyt w kolejności indeksu |
| `Index Only Scan` | odpowiada z samego indeksu | wszystkie potrzebne kolumny są w indeksie |
| `Bitmap Index Scan` + `Bitmap Heap Scan` | najpierw zbiera adresy stron, potem czyta je w kolejności na dysku | średnia liczba wierszy rozrzuconych po tabeli |
| `Nested Loop` | dla każdego wiersza z jednej strony szuka pasujących po drugiej | mało wierszy po pierwszej stronie i indeks po drugiej |
| `Hash Join` | buduje w pamięci tablicę haszującą z jednego zbioru i sprawdza w niej drugi | łączenie dużych zbiorów warunkiem równości |
| `Merge Join` | przechodzi równolegle po dwóch posortowanych zbiorach | oba zbiory są już posortowane, np. przez indeksy |

Żaden z tych węzłów nie jest z natury zły. Problemem jest węzeł dobrany do innej liczby wierszy, niż faktycznie przez niego przeszła.

Na co patrzeć w wyjściu (czytając od najbardziej zagnieżdżonych strzałek `->` ku górze):

1. **`Buffers: shared hit=X read=Y`:** liczba stron, których dotknęło zapytanie. Jedna strona to **8 KiB** (`hit` = trafienie w RAM `shared_buffers`, `read` = odczyt z systemu operacyjnego, czyli z jego pamięci podręcznej lub z dysku). Czas zależy od tego, co akurat jest w pamięci, a liczba stron jest powtarzalna. Zapytanie zwracające 5 wierszy, które dotyka 45 000 stron (ok. 350 MB), na laptopie może wydawać się szybkie, ale przy wielu równoległych wywołaniach zajmie procesor i wypchnie z pamięci inne dane.
2. **Estymowane `rows=` vs rzeczywiste `actual ... rows=` (oraz `loops=`):** jeśli planer szacował `rows=3`, a wyszło `actual rows=85000`, mógł wybrać `Nested Loop` zamiast `Hash Join` i powtórzyć wewnętrzną operację 85 000 razy (`loops=`). Pierwszy krok naprawczy: `ANALYZE nazwa_tabeli;`.
3. **`Rows Removed by Filter: 53804`:** znak, że skan przeczytał kilkadziesiąt tysięcy wierszy i je odrzucił. Jeśli zapytanie zwraca niewiele wierszy, to miejsce na indeks.
4. **`Buffers: temp read=... written=...` (lub `Sort Method: external merge Disk`):** operacja `ORDER BY` lub `Hash Join` nie zmieściła się w pamięci `work_mem` (limit pamięci na pojedyncze sortowanie lub haszowanie, domyślnie 4 MB) i zapisała pliki tymczasowe na dysk.

## 2. Prawdziwy eksperyment na 100 000 pozycji GPS w `sip.pozycje_pojazdow`

Do partycjonowanej tabeli `sip.pozycje_pojazdow` (`sip.pozycje_2026_11` dla listopada + `sip.pozycje_2026_12` dla grudnia) ładujemy 100 000 pomiarów GPS, a potem liczymy próbki z jednej godziny `2026-12-10 00:00..01:00`:

```sql
INSERT INTO sip.pozycje_pojazdow (pojazd_id, linia_id, zarejestrowano_o, opoznienie_sec)
SELECT
    (gs % 200) + 1,
    (gs % 20) + 1,
    TIMESTAMPTZ '2026-11-15 00:00:00+00' + (gs * INTERVAL '30 seconds'),
    (gs % 300) - 30
FROM generate_series(1, 100000) AS gs;

ANALYZE sip.pozycje_pojazdow;

EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) FROM sip.pozycje_pojazdow
WHERE zarejestrowano_o >= '2026-12-10 00:00+00'
  AND zarejestrowano_o <  '2026-12-10 01:00+00';
```

### Krok A: Przed założeniem indeksu (`Seq Scan` na jednej partycji)

```text
Aggregate  (cost=1259.15..1259.16 rows=1 width=8) (actual time=1.447..1.447 rows=1 loops=1)
  Buffers: shared hit=450
  ->  Seq Scan on pozycje_2026_12 pozycje_pojazdow  (cost=0.00..1258.86 rows=114 width=0) (actual time=0.665..1.443 rows=120 loops=1)
        Filter: ((zarejestrowano_o >= '2026-12-10 00:00:00+00'::timestamp with time zone) AND (zarejestrowano_o < '2026-12-10 01:00:00+00'::timestamp with time zone))
        Rows Removed by Filter: 53804
        Buffers: shared hit=450
Planning Time: 0.168 ms
Execution Time: 1.460 ms
```

Co mówi ten plan:
- partycja listopadowa `pozycje_2026_11` **w ogóle nie pojawiła się w planie** (*partition pruning*: planer pominął ją, bo jej zakres dat nie pasuje do warunku),
- w partycji grudniowej baza przeczytała wszystkie **450 stron** i odrzuciła 53 804 wiersze, żeby znaleźć 120 pasujących.

Jak czytać sam węzeł `Seq Scan`? Pierwszy nawias to przewidywania, drugi to pomiar:

- `cost=0.00..1258.86` to koszt do zwrócenia pierwszego wiersza i wszystkich wierszy, w umownych jednostkach,
- `rows=114` to liczba wierszy, których planer się spodziewał, a `width=0` to szacowany rozmiar wiersza przekazywanego wyżej (zero, bo `count(*)` nie potrzebuje żadnej kolumny),
- `actual time=0.665..1.443` to milisekundy do pierwszego i ostatniego wiersza,
- `rows=120 loops=1` to liczba wierszy zwróconych w rzeczywistości i liczba wykonań węzła.

Szacunek 114 przy wyniku 120 jest bardzo dobry, więc planer wiedział, co robi: nie miał po prostu indeksu, z którego mógłby skorzystać. Czas węzła nadrzędnego (`Aggregate`) obejmuje czas jego dzieci, więc liczb z kolejnych poziomów nie dodaje się do siebie.

### Krok B: Po dodaniu malutkiego indeksu `BRIN`

```sql
CREATE INDEX idx_pozycje_ts_brin
    ON sip.pozycje_pojazdow USING brin (zarejestrowano_o);
```

Indeks założony na tabeli głównej powstaje w każdej partycji osobno i dostaje tam własną nazwę, dlatego w planie widać `pozycje_2026_12_zarejestrowano_o_idx`, a nie `idx_pozycje_ts_brin`.

```text
Aggregate  (cost=664.61..664.62 rows=1 width=8) (actual time=1.230..1.230 rows=1 loops=1)
  Buffers: shared hit=264
  ->  Bitmap Heap Scan on pozycje_2026_12 pozycje_pojazdow  (cost=12.06..664.32 rows=114 width=0) (actual time=1.034..1.225 rows=120 loops=1)
        Recheck Cond: ((zarejestrowano_o >= '2026-12-10 00:00:00+00'::timestamp with time zone) AND (zarejestrowano_o < '2026-12-10 01:00:00+00'::timestamp with time zone))
        Rows Removed by Index Recheck: 30600
        Heap Blocks: lossy=256
        Buffers: shared hit=264
        ->  Bitmap Index Scan on pozycje_2026_12_zarejestrowano_o_idx  (cost=0.00..12.03 rows=13484 width=0) (actual time=0.011..0.012 rows=2560 loops=1)
              Index Cond: ((zarejestrowano_o >= '2026-12-10 00:00:00+00'::timestamp with time zone) AND (zarejestrowano_o < '2026-12-10 01:00:00+00'::timestamp with time zone))
              Buffers: shared hit=8
Planning Time: 0.294 ms
Execution Time: 1.253 ms
```

W nowym planie zamiast jednego węzła czytającego tabelę są dwa. Dolny, `Bitmap Index Scan`, ustala na podstawie indeksu, które strony mogą zawierać szukany czas. Górny, `Bitmap Heap Scan`, czyta te strony i sprawdza warunek jeszcze raz na każdym wierszu (`Recheck Cond`). Zmierzona w dolnym węźle liczba `rows=2560` to nie są prawdziwe wiersze: `BRIN` nie zna pojedynczych wierszy, więc podaje umowne 10 na każdą wskazaną stronę (256 stron daje 2560).

Rozmiar partycji grudniowej i jej indeksu `BRIN`:

```text
 tabela_grudzien | indeks_brin
-----------------+-------------
 3600 kB         | 24 kB
```

Indeks `BRIN` zajmuje **24 kB** i zmniejszył liczbę odczytanych stron o ponad 40% (`450 → 264`). `Heap Blocks: lossy=256` to dwie grupy po 128 stron: indeks wskazał je w całości, a baza sprawdziła w nich każdy wiersz, stąd `Rows Removed by Index Recheck: 30600`. Szukana godzina leży tylko w drugiej grupie. Pierwsza też pasuje, bo na początku tabeli są trzy pozycje z 19 grudnia ze skryptu startowego, a `BRIN` pamięta dla grupy tylko najmniejszą i największą wartość. Kilka wierszy zapisanych nie po kolei wystarcza więc, żeby osłabić ten indeks. Mniejsze `pages_per_range` (np. 32) dałoby dokładniejsze trafienie kosztem nieco większego indeksu. B-Tree odczytałby kilka stron, ale zajmowałby więcej miejsca niż `BRIN` i spowalniał każdy zapis.

## Ćwiczenia

1. **Zagadka `Seq Scan` na małej tabeli:** masz w tabeli `sip.linie` 4 wiersze i indeks `UNIQUE` na kolumnie `numer`, a `EXPLAIN ANALYZE SELECT * FROM sip.linie WHERE numer = '175'` pokazuje **`Seq Scan`**. Czy indeks jest zepsuty? Wyjaśnij zachowanie planera.
2. **Pułapka mnożnika `loops=`:** w węźle podrzędnym `Nested Loop` widzisz `(actual time=0.050..0.080 rows=1 loops=10000)`. Ile **łącznie** czasu spędziła baza w tym węźle?

<details><summary>Rozwiązania referencyjne</summary>

1. Indeks jest sprawny. Cała tabela `sip.linie` z 4 wierszami mieści się na **jednej stronie 8 KiB** (`shared hit=1`). Gdyby PostgreSQL użył indeksu B-Tree, musiałby przeczytać najpierw stronę korzenia indeksu (`shared hit=1`), a potem i tak tę samą stronę tabeli (`shared hit=2`). Na małych tabelach `Seq Scan` jest tańszy.
2. W `EXPLAIN ANALYZE` wartości `actual time` oraz `rows` w wewnętrznym dziecku pętli są podawane jako **średnia na jedną iterację `loops`**. Łączny czas spędzony w tym węźle to `0.080 ms × 10 000 = 800 ms`. Mnóż więc `actual time` przez `loops`. Wyjątkiem są plany równoległe: tam `loops` liczy procesy, które pracują jednocześnie, więc iloczyn to łączny czas pracy, a nie czas oczekiwania.

</details>

## Ściągawka

| Element planu `EXPLAIN (ANALYZE, BUFFERS)` | Co oznacza i jak reagować |
|---|---|
| `Seq Scan` na tabeli mającej < kilkadziesiąt stron | Normalne, indeks niczego nie przyspieszy |
| `Seq Scan` + ogromne `Rows Removed by Filter` | Brakuje pasującego indeksu (lub warunek w `WHERE` blokuje indeks) |
| `Bitmap Index Scan` → `Bitmap Heap Scan` | Typowy plan przy średniej liczbie wierszy lub łączeniu 2 indeksów |
| `Index Only Scan` + `Heap Fetches: 0` | Cały wynik pobrany z indeksu, bez sięgania do tabeli |
| `actual time=0.1..0.2 loops=5000` | Rzeczywisty koszt węzła to `0.2 ms × 5000 = 1000 ms` |
| `Buffers: temp written=...` | Sortowanie lub haszowanie nie zmieściło się w pamięci — uprość zapytanie, dodaj indeks pod `ORDER BY` lub podnieś `work_mem` dla tej transakcji (`SET LOCAL`); globalnie ostrożnie, bo limit dotyczy każdej operacji w każdym połączeniu |

## Podsumowanie

1. Uruchamiaj `EXPLAIN (ANALYZE, BUFFERS)` (dla zapytań zapisujących — wewnątrz `BEGIN; ... ROLLBACK;`) i patrz na liczbę czytanych stron **`Buffers`** oraz iloczyn `actual time × loops`.
2. Rozbieżność rzędu wielkości między szacowanym a rzeczywistym `rows=` naprawiaj świeżym `ANALYZE` (a przy skorelowanych kolumnach przez `CREATE STATISTICS`).
3. Na bardzo małych tabelach testowych planer zwykle wybierze `Seq Scan`. Plany sprawdzaj na ilości danych zbliżonej do produkcyjnej, np. z `generate_series`, z podobnym rozkładem wartości.

<!-- nawigacja -->

---

**Poprzedni moduł:** [6. Indeksy z perspektywy programisty](06-indeksy.md) · **Następny moduł:** [8. Optymalizacja typowych problemów aplikacyjnych](08-optymalizacja-aplikacji.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
