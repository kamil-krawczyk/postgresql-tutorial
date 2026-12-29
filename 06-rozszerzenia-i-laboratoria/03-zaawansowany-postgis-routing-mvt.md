---
id: "3"
title: "Zaawansowany PostGIS: pgRouting i kafelki MVT"
difficulty: "advanced"
section: "06-rozszerzenia-i-laboratoria"
prerequisites:
  - "02-modelowanie/11-postgis.md"
  - "06-rozszerzenia-i-laboratoria/02-pgvector-wyszukiwanie-hybrydowe.md"
---

# 3. Zaawansowany PostGIS: `pgRouting` i kafelki MVT

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [11. Praktyczne wprowadzenie do PostGIS dla aplikacji](../02-modelowanie/11-postgis.md) oraz [2. `pgvector` i wyszukiwanie hybrydowe (FTS + wektory)](02-pgvector-wyszukiwanie-hybrydowe.md)
- **Cele nauki:**
  1. Modelować graf sieci drogowej/przystankowej i wyznaczać najkrótsze trasy w bazie za pomocą **`pgRouting`** (algorytmy **Dijkstra** i **A***).
  2. Generować binarne wektorowe kafelki mapowe (**MVT — Mapbox Vector Tiles**) prosto z PostGIS funkcją **`ST_AsMVT`** i serwować je z Go bez osobnego serwera GIS.
  3. Optymalizować zapytania przestrzenne przez upraszczanie geometrii (`ST_SimplifyPreserveTopology`), dobór SRID (`3857` vs `4326`) oraz indeksy `GiST` i `SP-GiST`.

---

W [module 11 części 2](../02-modelowanie/11-postgis.md) opisane są punkty przystanków i odległości `ST_DWithin`. Odległość w linii prostej nie wystarcza jednak do dwóch zadań: **wyznaczenia trasy po ulicach**, także jednokierunkowych, oraz **pokazania tysięcy przystanków na mapie w przeglądarce** bez wysyłania ich wszystkich naraz.

Częste rozwiązanie to osobny silnik tras i osobny serwer map, czyli dwa dodatkowe systemy z własną kopią danych o przystankach i ulicach. Przy dużym serwisie mapowym ma to sens. Gdy jednak trasy mieszczą się w granicach jednego miasta, a mapa ma kilka warstw z bazy, oba zadania da się obsłużyć w tym samym PostgreSQL, w którym leżą dane. W module zbudujesz mały graf ulic i wyznaczysz na nim trasę z uwzględnieniem dróg jednokierunkowych, wygenerujesz kafelek mapy jednym zapytaniem i zadbasz o to, żeby rozbudowana geometria i niewłaściwy układ współrzędnych nie spowalniały odczytów.

*(Zapytania sprawdzono na PostgreSQL 17 z PostGIS 3.7 i pgRouting 4.1. Gotowe obrazy `pgrouting/pgrouting` zawierają oba rozszerzenia (są tylko dla `amd64`, więc na Apple Silicon działają w emulacji). W nowym kontenerze utwórz najpierw schemat: `CREATE SCHEMA sip;`.)*

## 1. Jak to działa: graf sieci i `pgRouting` (`pgr_dijkstra`)

`pgRouting` rozszerza PostGIS o algorytmy grafowe działające w pamięci na wynikach zapytania SQL. Sieć ulic opisuje się jako **graf**: skrzyżowania to węzły, a odcinki między nimi to krawędzie, każda z kosztem przejazdu. Algorytm Dijkstry znajduje drogę o najmniejszej sumie kosztów. Podstawą jest tabela krawędzi (`id`, `source`, `target`, `cost`, `reverse_cost`):
- `cost` — czas przejazdu (lub długość) od `source` do `target`,
- `reverse_cost` — koszt w przeciwną stronę (`-1` oznacza ulicę **jednokierunkową**).

```sql
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS pgrouting;

CREATE TABLE sip.odcinki_sieci (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source       bigint NOT NULL,
    target       bigint NOT NULL,
    czas_sec     double precision NOT NULL,
    reverse_sec  double precision NOT NULL DEFAULT -1, -- -1 = jednokierunkowy
    geom         geometry(LineString, 4326) NOT NULL
);

CREATE INDEX idx_odcinki_geom_gist ON sip.odcinki_sieci USING gist (geom);
```

Węzły (`source`, `target`) muszą być wspólne dla stykających się odcinków. Jeśli dwie ulice przecinają się na mapie, ale nie mają wspólnego węzła, algorytm uzna je za niepołączone. Przygotowanie takiego grafu z danych OpenStreetMap to zwykle najbardziej pracochłonna część.

Mały graf do prób ma dwie drogi z węzła `1` do `5`: dłuższą dwukierunkową przez węzeł `3` i krótszy jednokierunkowy skrót przez węzeł `4`:

```sql
INSERT INTO sip.odcinki_sieci (source, target, czas_sec, reverse_sec, geom)
SELECT s, t, c, r,
       ST_SetSRID(ST_MakeLine(ST_Point(21 + s * 0.01, 52.2), ST_Point(21 + t * 0.01, 52.2)), 4326)
FROM (VALUES (1, 2, 60, 60), (2, 3, 60, 60), (3, 5, 200, 200),
             (2, 4, 30, -1), (4, 5, 40, -1)) AS v(s, t, c, r);
```

Aby wyznaczyć najszybszą trasę z węzła `1` (Dworzec Centralny) do węzła `5` (Lotnisko Chopina) z uwzględnieniem ruchu jednokierunkowego (`directed => true`), wywołujesz `pgr_dijkstra`:

```sql
SELECT
    d.seq,
    d.node,
    d.edge,
    d.cost,
    d.agg_cost AS laczny_czas_sec,
    ST_AsGeoJSON(o.geom) AS geojson
FROM pgr_dijkstra(
    'SELECT id, source, target, czas_sec AS cost, reverse_sec AS reverse_cost FROM sip.odcinki_sieci',
    1, -- węzeł startowy
    5, -- węzeł docelowy
    directed => true
) AS d
LEFT JOIN sip.odcinki_sieci o ON o.id = d.edge
ORDER BY d.seq;
```

Dla grafu z przykładu trasa idzie skrótem i trwa 130 sekund (kolumnę `geojson` pominięto):

```text
 seq | node | edge | cost | laczny_czas_sec
-----+------+------+------+-----------------
   1 |    1 |    1 |   60 |               0
   2 |    2 |    4 |   30 |              60
   3 |    4 |    5 |   40 |              90
   4 |    5 |   -1 |    0 |             130
(4 rows)
```

Każdy wiersz to węzeł na trasie i krawędź, którą się z niego wyjeżdża; `agg_cost` to czas potrzebny, żeby do tego węzła dotrzeć, a `edge = -1` oznacza koniec. Po zamianie węzłów (z `5` do `1`) skrót odpada, bo jest jednokierunkowy, i trasa przez węzeł `3` trwa 320 sekund.

Gdy graf ma setki tysięcy krawędzi, zamiast pełnego `pgr_dijkstra` użyj **`pgr_aStar`** (algorytm A* z heurystyką współrzędnych `x1, y1, x2, y2`) i zawężaj podzapytanie krawędzi do prostokąta otaczającego (*bounding box*) `WHERE geom && ST_Expand(...)`, żeby `pgRouting` nie wczytywał całego kraju dla trasy po jednej dzielnicy. Zbyt ciasny prostokąt ukryje objazd: wynik będzie pusty albo dłuższy od najlepszego.

## 2. Jak to działa: wektorowe kafelki mapowe MVT (`ST_AsMVT`) prosto z bazy

Wysłanie 20 000 przystanków jako GeoJSON obciąża sieć i przeglądarkę, choć na ekranie widać tylko część. Mapy w przeglądarce nie pobierają więc danych o całym mieście. Biblioteki (MapLibre GL, Mapbox) pobierają binarne **kafelki wektorowe MVT**, czyli wycinki mapy dla danego powiększenia i położenia, w schemacie `/tiles/{z}/{x}/{y}.mvt` (układ Web Mercator **`SRID 3857`**).

PostGIS potrafi wygenerować gotowy binarny kafelek `bytea` **jednym zapytaniem SQL** (`ST_TileEnvelope` + `ST_AsMVTGeom` + `ST_AsMVT`), a handler w Go przekazuje te bajty z nagłówkiem `Content-Type: application/vnd.mapbox-vector-tile` i cache HTTP. Handler musi sprawdzić zakres `z`, `x` i `y`, bo dla kafelka spoza siatki `ST_TileEnvelope` zwraca błąd.

```mermaid
flowchart LR
    MAP["Mapa (MapLibre GL): GET /tiles/13/4572/2698.mvt"] --> GO["Serwer Go (pgx + Cache-Control)"]
    GO -->|"ST_TileEnvelope(z, x, y)"| PG["PostGIS: indeks GiST (SRID 3857)"]
    PG -->|"ST_AsMVTGeom + ST_AsMVT"| GO
    GO -->|"bytea (kilka KB)"| MAP
```

Zapytanie generujące kafelek dla warstwy przystanków zakłada tabelę `sip.przystanki_geo` z kolumnami `id`, `kod`, `nazwa` i `geom_3857 geometry(Point, 3857)` z indeksem `GiST`. Żaden wcześniejszy moduł jej nie tworzy, a nasz schemat nie przechowuje współrzędnych, więc przygotuj ją z przykładowymi, wymyślonymi punktami w okolicy centrum Warszawy:

```sql
CREATE TABLE sip.przystanki_geo (
    id        bigint PRIMARY KEY,
    kod       text NOT NULL,
    nazwa     text NOT NULL,
    geom_3857 geometry(Point, 3857) NOT NULL
);
CREATE INDEX idx_przystanki_geo_gist ON sip.przystanki_geo USING gist (geom_3857);

INSERT INTO sip.przystanki_geo (id, kod, nazwa, geom_3857)
SELECT id, kod, nazwa,
       ST_Transform(ST_SetSRID(ST_MakePoint(21.0 + id * 0.002, 52.23 + id * 0.001), 4326), 3857)
FROM sip.przystanki;
```

Punkty zapisujemy w układzie `3857` (tym, w którym mapy w przeglądarce dzielą świat na kafelki), dlatego `ST_Transform` przelicza je z długości i szerokości geograficznej. Samo zapytanie przyjmuje numer poziomu i współrzędne kafelka jako parametry `$1`, `$2`, `$3`, które wypełnia serwer. W `psql` wstaw za nie konkretne liczby, na przykład `13`, `4574` i `2696`:

```sql
WITH bounds AS (
    SELECT
        ST_TileEnvelope($1, $2, $3) AS geom,
        ST_TileEnvelope($1, $2, $3, margin => 64.0 / 4096) AS geom_z_buforem
),
mvt_dane AS (
    SELECT
        p.id,
        p.kod,
        p.nazwa,
        ST_AsMVTGeom(
            p.geom_3857,
            bounds.geom,
            4096, -- rozdzielczość kafelka
            64,   -- bufor na etykiety przy krawędzi
            true  -- przycinaj geometrię do kafelka
        ) AS geom
    FROM sip.przystanki_geo p, bounds
    WHERE p.geom_3857 && bounds.geom_z_buforem
)
SELECT ST_AsMVT(mvt_dane, 'przystanki', 4096, 'geom') AS tile
FROM mvt_dane
WHERE geom IS NOT NULL;
```

Warunek `&&` używa prostokąta powiększonego o ten sam bufor 64 jednostek, który dostaje `ST_AsMVTGeom`. Bez tego przystanek leżący tuż za krawędzią nie trafiłby do kafelka i jego symbol byłby ucięty. Przy małym powiększeniu jeden kafelek obejmuje wszystkie przystanki, dlatego potrzebny jest limit, grupowanie lub ukrycie warstwy.

## 3. Upraszczanie geometrii i indeksy `GiST` vs `SP-GiST`

- **Upraszczanie tras dla niskich zoomów (`z < 11`):** rysowanie linii autobusowej o 5000 wierzchołków na widoku całego województwa zwiększa rozmiar kafelka bez widocznej różnicy. Funkcja **`ST_SimplifyPreserveTopology(geom_3857, tolerancja_m)`** (np. zależna od poziomu zoomu `z`) zmniejsza liczbę punktów z zachowaniem kształtu w granicach tolerancji.
- **Indeks `GiST` vs `SP-GiST`:** dla większości danych przestrzennych (punkty, linie, poligony) używa się `GiST` (R-tree), który wspiera operator najbliższego sąsiada `<->` (*KNN*). Indeks **`SP-GiST`** (quadtree / k-d tree) bywa szybszy i mniejszy dla dużych zbiorów **samych punktów** (np. miliony punktów GPS w jednej tabeli).

> **Pułapka (brak indeksu na `SRID 3857`):** Jeśli przechowujesz geometrię w `SRID 4326` (WGS84), a w zapytaniu MVT piszesz `WHERE ST_Transform(geom, 3857) && ST_TileEnvelope(z, x, y)`, PostgreSQL **nie użyje indeksu `GiST` na `geom`**. Masz dwa wyjścia: (1) transformuj sam prostokąt kafelka w drugą stronę (`WHERE geom && ST_Transform(ST_TileEnvelope(z, x, y), 4326)`), albo (2) trzymaj wygenerowaną/zindeksowaną kolumnę `geom_3857`.

## Ćwiczenia

1. Dlaczego w zapytaniu `pgr_dijkstra` warto ograniczyć podzapytanie krawędzi warunkiem `WHERE geom && ST_Expand(...)` zamiast przekazywać całą tabelę `sip.odcinki_sieci`?
2. Jak uniknąć pełnego skanu tabeli (`Seq Scan`) w zapytaniu `ST_AsMVT`, gdy tabela ma indeks `GiST` na kolumnie w układzie `SRID 4326`, a kafelki MVT wymagają `SRID 3857`?

<details><summary>Rozwiązania referencyjne</summary>

1. `pgRouting` wczytuje wynik wewnętrznego zapytania SQL w całości do pamięci RAM i buduje z niego graf w locie przy każdym wywołaniu. Zawężenie krawędzi operatorem `&&` (korzystającym z indeksu `GiST`) do rozszerzonego prostokąta obejmującego punkt startowy i docelowy zmniejsza liczbę krawędzi do wczytania, a to ona decyduje o czasie zapytania.
2. W warunku `WHERE` nie wywołuj `ST_Transform` na kolumnie tabeli — przetransformuj stały prostokąt kafelka: `WHERE p.geom && ST_Transform(bounds.geom, 4326)`, a samą kolumnę transformuj do `3857` dopiero wewnątrz `ST_AsMVTGeom(ST_Transform(p.geom, 3857), bounds.geom, ...)` dla wierszy, które przeszły filtr (albo utwórz indeks wyrażeniowy `USING gist (ST_Transform(geom, 3857))`).

</details>

## Ściągawka

| Funkcja / narzędzie | Zastosowanie |
|---|---|
| `pgr_dijkstra` / `pgr_aStar` | Wyznaczanie najkrótszej ścieżki w grafie sieci (`reverse_cost = -1` dla jednokierunkowych) |
| `ST_TileEnvelope(z, x, y)` | Prostokąt kafelka MVT w układzie Web Mercator (`SRID 3857`) |
| `ST_AsMVTGeom` + `ST_AsMVT` | Generowanie gotowego binarnego kafelka wektorowego prosto z PostgreSQL |
| `ST_SimplifyPreserveTopology` | Redukcja wierzchołków długich linii dla małych zoomów mapy |
| `GiST` vs `SP-GiST` | `GiST` jako domyślny wybór (także KNN `<->`); `SP-GiST` dla dużych zbiorów punktów |

## Podsumowanie

1. `pgRouting` liczy trasy na grafie w bazie; zawężaj krawędzie przez `&&` i indeks `GiST`.
2. `ST_AsMVT` pozwala serwować mapy wektorowe z PostGIS bez utrzymywania osobnego serwera GIS (GeoServer / Tegola).
3. Pilnuj zgodności SRID w warunku `WHERE`, aby transformacja układu współrzędnych nie wyłączyła indeksu przestrzennego.

<!-- nawigacja -->

---

**Poprzedni moduł:** [2. `pgvector` i wyszukiwanie hybrydowe (FTS + wektory)](02-pgvector-wyszukiwanie-hybrydowe.md) · **Następny moduł:** [4. Automatyzacja i federacja: `pg_partman`, `postgres_fdw` i `pg_cron`](04-fdw-pg-partman-ekosystem.md) · [Spis treści](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)
