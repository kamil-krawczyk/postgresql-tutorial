---
id: "4"
title: "Jak myśli Query Planner: statystyki i algorytmy złączeń"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/03-wal-checkpointy-pamiec.md"
---

# 4. Jak myśli Query Planner: statystyki i algorytmy złączeń

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [3. WAL, checkpointy i architektura pamięci](03-wal-checkpointy-pamiec.md) oraz znajomość `EXPLAIN (ANALYZE, BUFFERS)` z [części 3](../03-zaawansowany-sql/07-explain-analyze.md)
- **Cele nauki:**
  1. Zrozumieć, jakie statystyki zbiera `ANALYZE` w widoku `pg_stats` (MCV, histogramy, `n_distinct`, korelacja) i kiedy zawodzi założenie niezależności kolumn.
  2. Naprawiać błędne estymacje dla skorelowanych kolumn za pomocą **extended statistics** (`CREATE STATISTICS`).
  3. Rozróżniać trzy algorytmy złączeń (*Nested Loop*, *Hash Join*, *Merge Join*), dobierać `work_mem`, by unikać *spill to disk*, i rozumieć ograniczenia *parallel query*.

---

Query Planner w PostgreSQL jest optymalizatorem kosztowym (*cost-based optimizer*). Nie ma z góry ustalonych reguł w rodzaju „jest indeks, to go użyj”. Zanim wykona zapytanie, szacuje liczbę zwracanych wierszy (*kardynalność*) dla każdego warunku `WHERE` i `JOIN`, a na tej podstawie wybiera indeks i algorytm złączenia. **Zły plan często wynika z błędnego oszacowania liczby wierszy** (`rows=10` przy `actual rows=500000`), dlatego od porównania tych dwóch wartości warto zacząć analizę.

Typowy przypadek: zapytanie, które przez pół roku działało w milisekundach, pewnego ranka trwa minutę, choć ani kod, ani schemat się nie zmieniły. Zmieniły się dane, a planer liczy według starego obrazu albo według założeń, które dla twoich danych nie są prawdziwe. Kolejny indeks dodany na oślep może tu nic nie dać. W module zobaczysz, co planer wie o tabelach, przyłapiesz go na błędnym założeniu o niezależności kolumn i poprawisz to rozszerzonymi statystykami. Potem porównasz trzy sposoby łączenia tabel wraz z ich zapotrzebowaniem na pamięć, a na końcu sprawdzisz, kiedy jedno zapytanie może liczyć na kilku rdzeniach.

## 1. Jak to działa: co przechowuje `pg_stats`

Podczas `ANALYZE` PostgreSQL pobiera próbkę tabeli (domyślnie `300 * default_statistics_target` = `30 000` wierszy) i zapisuje statystyki każdej kolumny z osobna w widoku `pg_stats`:
- **`most_common_vals` (MCV) i `most_common_freqs`** — najczęstsze wartości i ich udział w próbce.
- **`histogram_bounds`** — granice kubełków dla pozostałych wartości (używane przy zakresach `<`, `>`, `BETWEEN`).
- **`n_distinct`** — liczba unikalnych wartości (liczba dodatnia to konkretna liczba, ujemna to ułamek tabeli, np. `-1.0` oznacza unikalność).
- **`correlation`** — jak bardzo fizyczna kolejność wierszy na dysku zgadza się z kolejnością wartości kolumny (`-1.0` do `1.0`). Wysoka `|correlation|` (np. dla `utworzono_o`) obniża szacowany koszt `Index Scan` i czyni indeks `BRIN` bardzo skutecznym.

Przykład użycia: jeśli w MCV kolumny `dzielnica` wartość `Piaseczno` ma udział `0.25`, to dla warunku `dzielnica = 'Piaseczno'` w tabeli z 40 000 wierszy planer oszacuje 10 000 wierszy. Ten udział nazywa się **selektywnością** warunku.

## 2. Pułapka niezależności kolumn i `CREATE STATISTICS`

Planer domyślnie zakłada, że **kolumny są od siebie statystycznie niezależne**: jeśli 25% rekordów to `Piaseczno`, a 25% rekordów ma `strefa_biletowa = 2`, planer mnoży prawdopodobieństwa ($0{,}25 \times 0{,}25 = 0{,}0625$, czyli `6,25%`), nawet jeśli **100% rekordów z Piaseczna leży w 2. strefie**.

Przykład na tabeli z 40 000 wierszy:

```sql
CREATE TABLE sip.demo_adresy (
    id              int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    dzielnica       text NOT NULL,
    strefa_biletowa int NOT NULL
);

INSERT INTO sip.demo_adresy (dzielnica, strefa_biletowa)
SELECT
    CASE (i % 4)
        WHEN 0 THEN 'Śródmieście'
        WHEN 1 THEN 'Mokotów'
        WHEN 2 THEN 'Wola'
        ELSE 'Piaseczno'
    END,
    CASE WHEN (i % 4) = 3 THEN 2 ELSE 1 END
FROM generate_series(1, 40000) AS i;

ANALYZE sip.demo_adresy;

EXPLAIN (ANALYZE, FORMAT TEXT)
SELECT count(*) FROM sip.demo_adresy
WHERE dzielnica = 'Piaseczno' AND strefa_biletowa = 2;
```

Planer oszacował `rows=2539`, a wierszy jest `10000` (błąd 4-krotny; próbka `ANALYZE` jest losowa, więc u ciebie estymata trochę się różni). Przy jednym `count(*)` nie ma to skutków, ale gdyby ten wynik łączył się z kolejną tabelą, zaniżona liczba wierszy mogłaby skłonić planer do `Nested Loop`:

```text
 Aggregate  (cost=852.35..852.36 rows=1 width=8) (actual time=1.611..1.612 rows=1 loops=1)
   ->  Seq Scan on demo_adresy  (cost=0.00..846.00 rows=2539 width=0) (actual time=0.005..1.387 rows=10000 loops=1)
         Filter: ((dzielnica = 'Piaseczno'::text) AND (strefa_biletowa = 2))
         Rows Removed by Filter: 30000
```

Teraz utwórz rozszerzone statystyki wielokolumnowe (**extended statistics**) i powtórz `ANALYZE` + `EXPLAIN ANALYZE`:

```sql
CREATE STATISTICS sip.st_dzielnica_strefa (dependencies, ndistinct, mcv)
ON dzielnica, strefa_biletowa
FROM sip.demo_adresy;

ANALYZE sip.demo_adresy;

EXPLAIN (ANALYZE, FORMAT TEXT)
SELECT count(*) FROM sip.demo_adresy
WHERE dzielnica = 'Piaseczno' AND strefa_biletowa = 2;
```

Po dodaniu `CREATE STATISTICS` oszacowanie jest bliskie prawdy (`rows=9949` wobec `10000`):

```text
 Aggregate  (cost=870.87..870.88 rows=1 width=8) (actual time=1.572..1.572 rows=1 loops=1)
   ->  Seq Scan on demo_adresy  (cost=0.00..846.00 rows=9949 width=0) (actual time=0.003..1.346 rows=10000 loops=1)
         Filter: ((dzielnica = 'Piaseczno'::text) AND (strefa_biletowa = 2))
         Rows Removed by Filter: 30000
```

Rozszerzone statystyki mają granice. Rodzaj `dependencies` działa tylko dla warunków równości, a `mcv` pomaga, gdy dana kombinacja wartości jest na tyle częsta, że trafiła na listę. Nie obejmują też kolumn z różnych tabel.

## 3. Trzy algorytmy złączeń, `work_mem` i *spill to disk*

PostgreSQL wybiera między trzema strategiami `JOIN`:

| Algorytm | Jak działa | Kiedy wygrywa | Pułapka |
|---|---|---|---|
| **Nested Loop** | Dla każdego wiersza z zewnętrznej tabeli szuka pasujących w wewnętrznej (zwykle po indeksie) | Mała liczba wierszy po stronie zewnętrznej (`LIMIT`, selektywny filtr) | Bardzo wolny, gdy planer błędnie oszacuje `rows=10` zamiast `100 000` |
| **Hash Join** | Buduje w RAM (`work_mem`) tablicę haszującą z mniejszej tabeli, a potem skanuje większą | Duże złączenia po równości (`=`) bez sortowania | Gdy tablica nie mieści się w `work_mem`, jest dzielona na części zapisywane na dysku (*Batches > 1*) |
| **Merge Join** | Idzie równolegle po dwóch posortowanych strumieniach (z indeksu lub `Sort`) | Oba wejścia już posortowane lub duże złączenia z `ORDER BY` | Kosztowne sortowanie, jeśli brak indeksów i za mało `work_mem` |

Parametr **`work_mem`** (domyślnie `4MB`) określa limit pamięci **dla pojedynczej operacji** (`Sort`, `Hash`, `HashAggregate`) w obrębie zapytania. Operacje haszujące mogą użyć dwa razy więcej (`hash_mem_multiplier = 2`). Jedno złożone zapytanie może użyć wielokrotności `work_mem`, a każda z aktywnych sesji ma własne operacje.

Gdy w `EXPLAIN (ANALYZE, BUFFERS)` widzisz:
- `Sort Method: external merge Disk: 45120kB`, albo
- `Hash ... Batches: 16` i `temp written=...`,

oznacza to **spill to disk** (przelanie na dysk) — operacja nie zmieściła się w `work_mem` i zapisała pliki tymczasowe w `base/pgsql_tmp`. Globalne `work_mem = 512MB` przy setkach sesji grozi wyczerpaniem pamięci i zabiciem procesu przez system (OOM Killer), dlatego podnieś je tylko dla konkretnego zapytania:

```sql
BEGIN;
SET LOCAL work_mem = '64MB';
-- ciężkie zapytanie analityczne z GROUP BY / ORDER BY
COMMIT;
```

## 4. Parallel Query — kiedy PostgreSQL używa wielu rdzeni

Duży skan z agregacją na jednym rdzeniu trwa długo, choć pozostałe rdzenie serwera mogą być bezczynne. Podział pracy ma jednak koszt: trzeba uruchomić procesy pomocnicze i przesłać od nich wiersze, więc dla małych zapytań się nie opłaca. Każde równoległe zapytanie zajmuje też kilka rdzeni, a `work_mem` obowiązuje każdy proces z osobna, co przy dużym ruchu może zaszkodzić bardziej, niż pomóc.

PostgreSQL potrafi zrównoleglać skany, agregacje i `Hash Join` (`Gather` / `Gather Merge`, sterowane przez `max_parallel_workers_per_gather`, domyślnie `2`). Zapytanie **nie** zostanie zrównoleglone, gdy:
- wykonuje zapis (`INSERT`/`UPDATE`/`DELETE` w głównym planie; `CREATE INDEX` i `CREATE TABLE AS` wspierają parallel),
- wywołuje funkcję oznaczoną jako `PARALLEL UNSAFE` (to wartość domyślna każdej własnej funkcji, której nie oznaczysz jawnie inaczej),
- tabela jest mniejsza niż `min_parallel_table_scan_size` (`8MB`).

> **Pułapka:** Napisanie własnej funkcji SQL/PL/pgSQL bez klauzuli `PARALLEL SAFE` i użycie jej w `WHERE` blokuje *parallel query* dla całego zapytania. Funkcję, która liczy wynik tylko z argumentów, oznacz `IMMUTABLE PARALLEL SAFE`. Jeśli czyta tabele, właściwe jest `STABLE`, nie `IMMUTABLE`. PostgreSQL nie sprawdza tych oznaczeń, a błędne może dać złe wyniki.

## Ćwiczenia

1. W planie `EXPLAIN (ANALYZE, BUFFERS)` widzisz `Nested Loop`, w którym zewnętrzna gałąź ma `rows=15` (estymata), ale `actual rows=180000`, a warunek `WHERE` filtruje po `miasto = 'Warszawa' AND kod_pocztowy LIKE '00-%'`. Jaki jest prawdopodobny powód i jak go naprawić?
2. Dlaczego ustawienie globalnego `work_mem = '1GB'` na serwerze z 32 GB RAM i 200 połączeniami aplikacji jest groźne?

<details><summary>Rozwiązania referencyjne</summary>

1. Kolumny `miasto` i `kod_pocztowy` są silnie skorelowane. Planer pomnożył ich selektywności, jakby były niezależne, zaniżając estymatę (`15` zamiast `180 000`), i przez to wybrał `Nested Loop` zamiast `Hash Join`. Rozwiązanie: `CREATE STATISTICS st_miasto_kod (dependencies, mcv) ON miasto, kod_pocztowy FROM tabela;` + `ANALYZE tabela;`. Pomoże ono przy warunkach równości, ale nie przy `LIKE '00-%'` z wieloma różnymi kodami: w próbie na 200 tys. wierszy estymata się nie zmieniła. Skuteczniejsza jest kolumna z samym prefiksem kodu i statystyki na niej, a gdy zależność jest pełna, usunięcie zbędnego warunku.
2. `work_mem` obowiązuje **per węzeł operacji** (`Sort`, `Hash`, `Aggregate`) w **każdym** równoległym zapytaniu. Jeśli tylko 40 z 200 sesji uruchomi zapytanie z dwoma sortowaniami lub haszowaniem naraz, baza spróbuje zaalokować do `40 × 2 × 1 GB = 80 GB` RAM, co może uruchomić OOM Killera. Zabicie jednego procesu powoduje restart wszystkich połączeń PostgreSQL.

</details>

## Ściągawka

| Narzędzie / parametr | Kiedy stosować |
|---|---|
| `pg_stats` | Podgląd MCV, histogramów, `n_distinct` i `correlation` kolumny |
| `CREATE STATISTICS ... ON col1, col2` | Gdy warunki `WHERE` łączą skorelowane kolumny i estymaty odbiegają o rząd wielkości |
| `ALTER TABLE ... ALTER COLUMN ... SET STATISTICS 500` | Gdy wartości kolumny są rozłożone bardzo nierówno (więcej kubełków histogramu/MCV niż domyślne 100) |
| `SET LOCAL work_mem = '64MB'` | Ograniczenie `external merge Disk` / `Batches > 1` w raportach bez podnoszenia limitu dla wszystkich |
| `PARALLEL SAFE` | Oznaczenie funkcji bez efektów ubocznych, używanych w dużych zapytaniach |

## Podsumowanie

1. Zły plan często wynika ze złej estymacji liczby wierszy, więc porównuj `rows=` z `actual rows=` w `EXPLAIN (ANALYZE, BUFFERS)`.
2. Dla kolumn powiązanych domenowo (np. dzielnica + strefa, kraj + waluta) utwórz `CREATE STATISTICS`, bo planer zakłada, że są niezależne.
3. Kontroluj `work_mem` per sesja/transakcja zamiast zawyżać go globalnie, a własne funkcje bez efektów ubocznych oznaczaj jako `PARALLEL SAFE`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [3. WAL, checkpointy i architektura pamięci](03-wal-checkpointy-pamiec.md) · **Następny moduł:** [5. Diagnostyka incydentów na żywo](05-diagnostyka-na-zywo.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
