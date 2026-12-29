---
id: "1"
title: "Strony 8 KB, MVCC, HOT updates i TOAST"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "04-transakcje-i-integracja/09-higiena-produkcyjna.md"
---

# 1. Strony 8 KB, MVCC, HOT updates i TOAST

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [9. Codzienna higiena produkcyjna dla programisty](../04-transakcje-i-integracja/09-higiena-produkcyjna.md) oraz załadowany schemat [`02-modelowanie/sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql)
- **Cele nauki:**
  1. Zobaczyć układ 8-kilobajtowej strony (*heap page*) w PostgreSQL za pomocą `pageinspect` oraz zrozumieć kolumny systemowe `ctid`, `xmin` i `xmax`.
  2. Zrozumieć, kiedy aktualizacja działa jako **HOT (*Heap-Only Tuple*)**, jak dobierać `fillfactor` i dlaczego zbędne indeksy wyłączają HOT.
  3. Zrozumieć rolę map pomocniczych (**Visibility Map** i **Free Space Map**) oraz mechanizmu **TOAST** z kompresją `lz4` i `pglz`.

---

`UPDATE` w PostgreSQL tworzy nową wersję wiersza zamiast nadpisywać starą. O koszcie decyduje to, **gdzie trafi nowa wersja** i ile indeksów trzeba przy tym zmienić. Tabela z bieżącymi statusami pojazdów może przyjmować setki aktualizacji na sekundę. Zależnie od indeksów i ustawienia `fillfactor` każda z nich zmieni jedną stronę tabeli albo także stronę w każdym indeksie.

Typowy objaw: tabela ma stale kilkaset wierszy, a zajmuje coraz więcej miejsca i każda aktualizacja obciąża wszystkie indeksy. Przyczyną bywa indeks dodany na często zmienianej kolumnie albo strona zapełniona do końca, na której nie ma już miejsca na nową wersję. Sam `UPDATE` niczym tego nie zdradza, bo w obu przypadkach wykonuje się poprawnie. Dlatego w tym module zajrzysz głębiej: obejrzysz układ strony i leżące na niej wersje wiersza, sprawdzisz, kiedy aktualizacja obywa się bez dotykania indeksów, poznasz dwie małe mapy towarzyszące tabeli i zobaczysz, co dzieje się z wartościami zbyt dużymi, żeby zmieścić się na stronie. Na tych pojęciach opierają się kolejne moduły, o sprzątaniu, dzienniku zmian i planerze.

## 1. Jak to działa: strona 8 KB i kolumny systemowe MVCC

Każda tabela (*heap*) i indeks w PostgreSQL składa się ze stron (bloków) o stałym rozmiarze **8 KB** (`8192` bajty). Strona jest najmniejszą porcją, jaką baza czyta z dysku i trzyma w pamięci: nawet dla jednego wiersza wczytuje całe 8 KB, dlatego koszt zapytań mierzy się w stronach. Na początku strony leży 24-bajtowy nagłówek (`PageHeaderData`), za nim rośnie w dół tablica wskaźników linii (*line pointers*, `lp`), a od końca strony rosną w górę właściwe krotki (*tuples*). Między nimi pozostaje wolna przestrzeń (*free space*).

```mermaid
flowchart LR
    H["PageHeader (24 B)"] --> LP["Line Pointers (lp 1, 2, 3...) ->"]
    LP --> FS["Wolne miejsce (Free Space)"]
    FS --> T["<- Krotki (Tuples: xmin, xmax, dane)"]
```

Dzięki wskaźnikom linii reszta bazy adresuje wiersz numerem pozycji, a nie miejscem w bajtach, więc PostgreSQL może przesuwać dane wewnątrz strony bez poprawiania indeksów.

Każda krotka ma ukryte kolumny systemowe:
- **`ctid`** — fizyczny adres `(numer_strony, numer_wskaznika_lp)`, np. `(0,1)`. Zmienia się przy każdym `UPDATE`.
- **`xmin`** — identyfikator transakcji (XID), która wstawiła tę wersję krotki.
- **`xmax`** — identyfikator transakcji, która usunęła lub zaktualizowała tę wersję (`0`, jeśli krotka jest aktualna i nikt jej nie zablokował).

Zanim zajrzysz do wnętrza strony, uruchom w kontenerze `postgres:17` rozszerzenia inspekcyjne i stwórz tabelę testową z `fillfactor = 70` (zostawia 30% wolnego miejsca na każdej stronie właśnie na przyszłe aktualizacje HOT):

```sql
CREATE EXTENSION IF NOT EXISTS pageinspect;
CREATE EXTENSION IF NOT EXISTS pg_visibility;
CREATE EXTENSION IF NOT EXISTS pg_freespacemap;

CREATE TABLE sip.demo_hot (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    pojazd_nr      text NOT NULL,
    opoznienie_sec int NOT NULL,
    uwagi          text
) WITH (fillfactor = 70);

INSERT INTO sip.demo_hot (pojazd_nr, opoznienie_sec, uwagi)
VALUES ('BUS-101', 10, 'OK');

SELECT ctid, xmin, xmax, pojazd_nr, opoznienie_sec FROM sip.demo_hot;
```

Przykładowe wyjście na `postgres:17`:

```text
 ctid  | xmin | xmax | pojazd_nr | opoznienie_sec
-------+------+------+-----------+----------------
 (0,1) |  794 |    0 | BUS-101   |             10
```

## 2. Jak to działa: HOT updates (*Heap-Only Tuples*) i `fillfactor`

Gdy wykonujesz `UPDATE`, nowa wersja wiersza dostaje nowy `ctid`, więc **wszystkie indeksy na tej tabeli** musiałyby dostać nowy wpis wskazujący na nowy `ctid` — nawet jeśli zmieniła się tylko kolumna nieindeksowana (np. `opoznienie_sec`).

PostgreSQL unika tego dzięki mechanizmowi **HOT (*Heap-Only Tuple*)**, gdy spełnione są **dwa warunki naraz**:
1. Nie zmieniasz **żadnej kolumny występującej w jakimkolwiek indeksie** (w tym w `INCLUDE` lub warunku `WHERE` indeksu częściowego). Wyjątkiem od PostgreSQL 16 są indeksy BRIN: nie wskazują pojedynczych wierszy, więc nie wyłączają HOT.
2. Na **tej samej 8 KB stronie** jest wystarczająco dużo wolnego miejsca na nową wersję krotki.

Wtedy indeks nadal wskazuje na stary *line pointer* `(0,1)`, a PostgreSQL buduje wewnątrz strony łańcuch wskaźników `(0,1) -> (0,2) -> (0,3)` i nie dotyka żadnego indeksu.

Odczyt przez indeks trafia więc na `lp 1` i idzie łańcuchem do aktualnej wersji. Gdy starych wersji nikt już nie potrzebuje, miejsce po nich można zwolnić przy okazji zwykłej pracy na stronie, bez czekania na `VACUUM`, bo żaden indeks nie wskazuje na środek łańcucha.

Wykonaj dwa `UPDATE` kolumny nieindeksowanej `opoznienie_sec`, a następnie obejrzyj krotki na stronie `0` za pomocą `heap_page_items`. Funkcja `get_raw_page` zwraca stronę jako ciąg bajtów, a `heap_page_items` rozkłada ją na poszczególne wskaźniki i krotki. `t_infomask2` to pole bitowe w nagłówku krotki, z którego operator `&` wyciąga pojedyncze flagi:

```sql
UPDATE sip.demo_hot SET opoznienie_sec = 45 WHERE id = 1;
UPDATE sip.demo_hot SET opoznienie_sec = 90 WHERE id = 1;

SELECT ctid, xmin, xmax, pojazd_nr, opoznienie_sec FROM sip.demo_hot;

SELECT
    lp,
    t_ctid,
    t_xmin,
    t_xmax,
    (t_infomask2 & 16384) > 0 AS heap_hot_updated,
    (t_infomask2 & 32768) > 0 AS heap_only_tuple
FROM heap_page_items(get_raw_page('sip.demo_hot', 0));
```

Wynik z `postgres:17` pokazuje łańcuch HOT wewnątrz strony `0`:

```text
 ctid  | xmin | xmax | pojazd_nr | opoznienie_sec
-------+------+------+-----------+----------------
 (0,3) |  796 |    0 | BUS-101   |             90

 lp | t_ctid | t_xmin | t_xmax | heap_hot_updated | heap_only_tuple
----+--------+--------+--------+------------------+-----------------
  1 | (0,2)  |    794 |    795 | t                | f
  2 | (0,3)  |    795 |    796 | t                | t
  3 | (0,3)  |    796 |      0 | f                | t
```

Znaczenie flag z `t_infomask2`:
- `lp=1` ma `heap_hot_updated = t` (zaktualizowana przez HOT) i `t_ctid = (0,2)`.
- `lp=2` jest jednocześnie `heap_only_tuple = t` (nie ma do niej wpisu w indeksie PK) oraz `heap_hot_updated = t`.
- `lp=3` to aktualna wersja (`t_xmax = 0`).

Udział aktualizacji HOT pokazuje widok `pg_stat_user_tables`: porównaj `n_tup_hot_upd` z `n_tup_upd`. Liczniki rosną od ostatniego wyzerowania i odświeżają się z małym opóźnieniem, więc na produkcji porównuj przyrosty w czasie:

```sql
SELECT
    relname,
    n_tup_upd,
    n_tup_hot_upd,
    round(100.0 * n_tup_hot_upd / NULLIF(n_tup_upd, 0), 1) AS hot_pct
FROM pg_stat_user_tables
WHERE schemaname = 'sip'
ORDER BY n_tup_upd DESC;
```

> **Pułapka:** Dodanie „na wszelki wypadek” indeksu na często aktualizowanej kolumnie (np. `updated_at` albo `opoznienie_sec`) **wyłącza HOT** dla wszystkich `UPDATE`, które zmieniają tę kolumnę. Jeśli `updated_at` ustawia trigger, dotyczy to każdej aktualizacji. Rośnie wtedy ilość zapisywanych danych (*write amplification*) i rozmiar wszystkich indeksów tabeli.

## 3. Visibility Map (VM) i Free Space Map (FSM)

Oprócz głównego pliku tabeli PostgreSQL utrzymuje dwa małe pliki towarzyszące (*forks*):
- **Visibility Map (`_vm`)** — po 2 bity na każdą stronę 8 KB: bit `all_visible` (wszystkie krotki na stronie są widoczne dla każdej transakcji) i bit `all_frozen` (strona zamrożona przed XID wraparound). To dzięki `all_visible` zapytanie może wykonać **`Index Only Scan`** bez zaglądania do tabeli (*heap fetches = 0*), a `VACUUM` może pominąć całe niezmienione strony.
- **Free Space Map (`_fsm`)** — drzewo przechowujące przybliżoną ilość wolnego miejsca na każdej stronie (zaokrągloną do 32 bajtów), żeby `INSERT` wiedział, na którą stronę może dopisać nowy wiersz bez rozszerzania pliku.

Po uruchomieniu `VACUUM` możesz obejrzeć stan obu map dla `sip.demo_hot`:

```sql
VACUUM sip.demo_hot;
SELECT * FROM pg_visibility_map_summary('sip.demo_hot');
SELECT blkno, avail FROM pg_freespace('sip.demo_hot');
```

Wynik z `postgres:17`:

```text
 all_visible | all_frozen
-------------+------------
           1 |          0

 blkno | avail
-------+-------
     0 |  8096
```

Tabela ma jedną stronę. `VACUUM` oznaczył ją jako widoczną dla wszystkich (`all_visible`), ale jeszcze nie jako zamrożoną. `avail` mówi, że na stronie `0` wolne jest 8096 z 8192 bajtów: z trzech wersji wiersza została jedna, a po pozostałych miejsce odzyskano. Gdyby zajrzeć teraz funkcją `heap_page_items`, `lp 1` byłby już samym przekierowaniem na `lp 3`, więc indeks nadal trafia pod `(0,1)`.

## 4. Jak to działa: TOAST i kompresja `lz4` vs `pglz`

PostgreSQL nie pozwala, aby pojedyncza krotka przekroczyła rozmiar strony 8 KB. Kiedy kolumna zmiennej długości (`text`, `jsonb`, `bytea`, geometria PostGIS) sprawia, że wiersz przekracza próg **~2 KB** (`TOAST_TUPLE_THRESHOLD`), uruchamia się **TOAST** (*The Oversized-Attribute Storage Technique*):
1. Najpierw silnik próbuje **skompresować** wartość inline, czyli nadal wewnątrz wiersza.
2. Jeśli wiersz nadal jest za duży, wartość trafia w kawałkach po ~2 KB do ukrytej tabeli `pg_toast.pg_toast_<oid>`, a w głównej tabeli zostaje tylko 18-bajtowy wskaźnik.

W PostgreSQL 17 i 18 domyślny algorytm kompresji to `pglz` (od wersji 19 domyślny jest `lz4`, o ile serwer zbudowano z jego obsługą). Od PostgreSQL 14 możesz używać szybszego **`lz4`** (globalnie przez `default_toast_compression = 'lz4'` lub per kolumna).

Sprawdź różnicę na dużym raporcie JSONB/tekstowym (ok. 42 KB przed kompresją):

```sql
CREATE TABLE sip.demo_toast (
    id          int PRIMARY KEY,
    raport_pglz text COMPRESSION pglz,
    raport_lz4  text COMPRESSION lz4
);

INSERT INTO sip.demo_toast VALUES (
    1,
    repeat('{"pojazd":"BUS-101","linia":"175","opoznienie":45,"przystanek":"Dworzec Centralny"},', 500),
    repeat('{"pojazd":"BUS-101","linia":"175","opoznienie":45,"przystanek":"Dworzec Centralny"},', 500)
);

SELECT
    pg_column_size(raport_pglz)        AS pglz_bytes,
    pg_column_size(raport_lz4)         AS lz4_bytes,
    pg_column_compression(raport_pglz) AS comp_pglz,
    pg_column_compression(raport_lz4)  AS comp_lz4
FROM sip.demo_toast;
```

Wynik z `postgres:17`:

```text
 pglz_bytes | lz4_bytes | comp_pglz | comp_lz4
------------+-----------+-----------+----------
        584 |       267 | pglz      | lz4
```

W tym teście `lz4` zajął mniej niż połowę miejsca `pglz` (267 B i 584 B), ale dane to 500 kopii tego samego napisu. Dla JSON-a z losowymi wartościami (54 KB) oba algorytmy dały prawie ten sam wynik: `pglz` 24 295 B, `lz4` 24 590 B. Zaletą `lz4` jest mniejsze zużycie procesora, a nie mniejszy rozmiar. Zmiana ustawienia dotyczy nowo zapisywanych wartości; istniejące zostają skompresowane po staremu.

> **W produkcji:** Unikaj `SELECT *` na tabelach z dużym `jsonb` w TOAST. Dopóki nie odczytujesz kolumny TOAST w `SELECT` lub `WHERE`, PostgreSQL nie czyta tabeli `pg_toast`. `SELECT *` zmusza go do odczytu i dekompresji każdej wartości z osobna.

## Ćwiczenia

1. Dodaj indeks `CREATE INDEX idx_demo_hot_opoznienie ON sip.demo_hot (opoznienie_sec);`, zrób `UPDATE sip.demo_hot SET opoznienie_sec = 120 WHERE id = 1;` i sprawdź w `heap_page_items`, jak zmieniły się flagi `heap_hot_updated` i `heap_only_tuple`.
2. Kiedy dla tabeli warto obniżyć `fillfactor` ze standardowych `100` do `70–85`, a kiedy to zaszkodzi?

<details><summary>Rozwiązania referencyjne</summary>

1. Po utworzeniu indeksu na `opoznienie_sec` nowy wiersz utworzony przez `UPDATE` będzie miał `heap_only_tuple = f`, a poprzednia wersja `heap_hot_updated = f`. Aktualizacja przestała być HOT, bo wymagała dopisania nowego wpisu do `idx_demo_hot_opoznienie` (a przy okazji także do indeksu PK).
2. Obniżenie `fillfactor` do `70–85` opłaca się dla tabel z bardzo częstymi `UPDATE` kolumn nieindeksowanych (np. bieżący stan pojazdu, sesje, liczniki), bo rezerwuje miejsce na stronie pod łańcuchy HOT. Dla tabel typu *append-only* (np. `sip.pozycje_pojazdow`, logi audytowe) obniżenie `fillfactor` szkodzi: zostawia puste 15–30% każdej strony na dysku i w `shared_buffers`. Zmiana `fillfactor` przez `ALTER TABLE` działa na nowo zapisywane strony; istniejące zmienia dopiero przepisanie tabeli.

</details>

## Ściągawka

| Pojęcie / narzędzie | Rola w silniku PostgreSQL |
|---|---|
| Strona 8 KB + `ctid` | Fizyczny blok danych; `ctid = (blok, lp)` zmienia się przy każdym `UPDATE` |
| `xmin` / `xmax` | Identyfikatory transakcji kontrolujące widoczność krotki w MVCC |
| HOT update + `fillfactor` | Aktualizacja bez dotykania indeksów; wymaga braku zmian kolumn indeksowanych i wolnego miejsca na stronie |
| Visibility Map (`_vm`) | Umożliwia `Index Only Scan` bez zaglądania do sterty i przyspiesza `VACUUM` |
| Free Space Map (`_fsm`) | Wskazuje `INSERT`-om strony z wolnym miejscem |
| TOAST (`lz4` vs `pglz`) | Kompresja i wynoszenie dużych wartości (>~2 KB) poza główną stronę; `lz4` jest szybszy od `pglz` (domyślnego do PostgreSQL 18) |

## Podsumowanie

1. Każda tabela w PostgreSQL to ciąg 8-kilobajtowych stron; `UPDATE` dopisuje nową krotkę z nowym `ctid`, a widocznością sterują `xmin` i `xmax`.
2. **HOT** ogranicza rozrost indeksów przy częstych `UPDATE`, ale działa tylko wtedy, gdy nie zmieniają się kolumny indeksowane i na stronie jest miejsce (`fillfactor`).
3. Visibility Map decyduje o tym, czy `Index Only Scan` musi zaglądać do tabeli. Przy dużych `jsonb` i tekstach unikaj `SELECT *`, bo wymusza odczyt i dekompresję wartości z TOAST.

<!-- nawigacja -->

---

**Poprzednia część:** [4. Transakcje, migracje i integracja z Go](../04-transakcje-i-integracja/09-higiena-produkcyjna.md) · **Następny moduł:** [2. `autovacuum`, *bloat* i Transaction ID Wraparound](02-autovacuum-bloat-wraparound.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
