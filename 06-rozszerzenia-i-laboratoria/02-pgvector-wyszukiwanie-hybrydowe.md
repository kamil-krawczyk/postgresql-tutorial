---
id: "2"
title: "pgvector i wyszukiwanie hybrydowe (FTS + wektory)"
difficulty: "advanced"
section: "06-rozszerzenia-i-laboratoria"
prerequisites:
  - "03-zaawansowany-sql/05-wyszukiwanie-paginacja.md"
  - "06-rozszerzenia-i-laboratoria/01-timescaledb-telemetria-gps.md"
---

# 2. `pgvector` i wyszukiwanie hybrydowe (FTS + wektory)

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [5. Wyszukiwanie tekstowe i paginacja `keyset`](../03-zaawansowany-sql/05-wyszukiwanie-paginacja.md) oraz [1. TimescaleDB dla telemetrii GPS i szeregów czasowych](01-timescaledb-telemetria-gps.md)
- **Cele nauki:**
  1. Przechowywać *embeddings* w typie `vector(N)` rozszerzenia **`pgvector`** i dobierać metrykę odległości (kosinus `<=>`, L2 `<->`, iloczyn skalarny `<#>`).
  2. Rozróżniać indeksy przybliżone **HNSW** i **IVFFlat** oraz wiedzieć, jak działa filtrowanie przed/po indeksie (*iterative index scans*, od `pgvector 1.0` włączone domyślnie dla HNSW).
  3. Zbudować **wyszukiwanie hybrydowe (RRF: FTS + `pgvector`)** w jednym zapytaniu SQL.

---

Wyszukiwanie pełnotekstowe (`tsvector` + `pg_trgm` z części 3) znajduje dokładne nazwy („Dworzec Centralny”, „linia 175”), ale nie odpowie na pytanie: *„jak dojechać na samolot w nocy z centrum?”*, gdy w bazie jest „Lotnisko Chopina” i „N32”, a słowa „samolot” nie ma. Potrzebne jest porównanie znaczenia. Model językowy zamienia tekst na wektor liczb (*embedding*) tak, że teksty o podobnym znaczeniu mają bliskie sobie wektory. Takie wyszukiwanie słabiej radzi sobie z kolei z kodami przystanków i numerami linii (`N32`). Ten moduł łączy obie metody w PostgreSQL, bez synchronizowania drugiej bazy.

Druga baza oznaczałaby kopiowanie do niej tekstów, usuwanie z niej tego, co usunięto w PostgreSQL, i powtarzanie tam reguł dostępu, a każda rozbieżność wyszłaby jako wynik, którego użytkownik nie powinien zobaczyć. Zapiszesz więc wektory w zwykłej tabeli, wybierzesz metrykę i indeks, sprawdzisz, dlaczego filtr `WHERE` potrafi uciąć listę wyników, i połączysz oba rankingi w jednym zapytaniu.

*(Zapytania sprawdzono na PostgreSQL 17 z `pgvector 1.0.0` i wygenerowanymi wektorami. Przykład uruchamia obraz `pgvector/pgvector:pg17`; sprawdź w nim wersję przez `SELECT extversion FROM pg_extension WHERE extname = 'vector';`. W nowym kontenerze utwórz najpierw schemat: `CREATE SCHEMA sip;`.)*

## 1. Jak to działa: typ `vector`, metryki i indeksy HNSW vs IVFFlat

Uruchomienie obrazu w Podmanie:

```console
$ podman run -d --name pg-vector \
    -e POSTGRES_PASSWORD=postgres -p 55434:5432 \
    docker.io/pgvector/pgvector:pg17
```

Każdy dokument (np. komunikat pasażerski lub opis węzła przesiadkowego) otrzymuje wektor o stałym wymiarze (np. `vector(768)` lub `vector(1536)`, zależnie od modelu). Wektory liczy aplikacja. Wektorów z różnych modeli nie da się porównywać, więc zapisz też nazwę modelu: jego zmiana wymaga przeliczenia całej tabeli.

```sql
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE TABLE sip.baza_wiedzy (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tytul       text NOT NULL,
    tresc       text NOT NULL,
    aktywny     boolean NOT NULL DEFAULT true,
    tsv         tsvector GENERATED ALWAYS AS (
                    to_tsvector('simple', coalesce(tytul, '') || ' ' || coalesce(tresc, ''))
                ) STORED,
    embedding   vector(768) NOT NULL
);

CREATE INDEX idx_bw_tsv_gin ON sip.baza_wiedzy USING gin (tsv);
CREATE INDEX idx_bw_embedding_hnsw ON sip.baza_wiedzy
    USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64);
```

Dobierz operator i klasę operatorów indeksu do metryki modelu embeddingów:
- **`<=>` (`vector_cosine_ops`)** — odległość kosinusowa (*cosine distance*, `1 - cosine_similarity`); używana przez większość modeli tekstowych.
- **`<->` (`vector_l2_ops`)** — odległość euklidesowa L2.
- **`<#>` (`vector_ip_ops`)** — ujemny iloczyn skalarny (*inner product*); najszybszy, jeśli wektory są już znormalizowane do długości 1.

Na wektorach o dwóch wymiarach widać, co mierzy odległość kosinusowa: kąt między nimi, a nie ich długość.

```sql
SELECT round(('[1,0]'::vector <=> '[1,0]')::numeric, 3)  AS ten_sam_kierunek,
       round(('[1,0]'::vector <=> '[1,1]')::numeric, 3)  AS podobny,
       round(('[1,0]'::vector <=> '[0,1]')::numeric, 3)  AS prostopadly,
       round(('[1,0]'::vector <=> '[-1,0]')::numeric, 3) AS przeciwny;
```

```text
 ten_sam_kierunek | podobny | prostopadly | przeciwny
------------------+---------+-------------+-----------
            0.000 |   0.293 |       1.000 |     2.000
(1 row)
```

Im mniejsza wartość, tym teksty są bliższe, więc wyniki sortuje się rosnąco. Bez indeksu baza liczy odległość do każdego wiersza. Wynik jest wtedy dokładny, ale czas rośnie razem z tabelą. **HNSW** buduje wielowarstwowy graf, w którym każdy wektor zna swoich bliskich sąsiadów, i wyszukiwanie przechodzi po nim coraz bliżej pytania (`m` to liczba sąsiadów, `ef_construction` staranność budowy). **IVFFlat** dzieli wektory na grupy (`lists`) i przeszukuje tylko kilka najbliższych (`probes`).

Indeks wektorowy jest przybliżony: przeszukuje tylko część danych, więc może pominąć niektóre z najbliższych wyników. *Recall* to odsetek tych, które znalazł. **HNSW vs IVFFlat — który indeks wybrać?**

| Cecha | HNSW *(zalecany domyślnie)* | IVFFlat |
|---|---|---|
| Jakość wyników (*recall*) i szybkość | Bardzo wysoka | Niższa, zależy od doboru `lists` i `probes` |
| Budowanie na pustej tabeli | Tak (można dodać przed wstawieniem danych) | Nie (wymaga istniejących danych do treningu klastrów k-means) |
| Pamięć i czas budowy | Większe zużycie RAM i wolniejszy build (`maintenance_work_mem`) | Mniejszy rozmiar, szybsza budowa |

> **Pułapka (filtrowanie `WHERE aktywny = true` + indeks wektorowy):** indeks HNSW zbiera porcję `ef_search = 40` najbliższych kandydatów, a `WHERE` odsiewa ich dopiero potem. **Iteracyjne skanowanie** (od `pgvector 0.8`) w razie potrzeby dobiera kolejne porcje, aż zbierze tyle wierszy, ile żąda `LIMIT`, albo dojdzie do limitu `hnsw.max_scan_tuples`. Od `pgvector 1.0` jest domyślnie włączone (`hnsw.iterative_scan = strict_order`), a w starszych wersjach trzeba je włączyć samemu. W próbie na 5000 wierszy, z których 2% było aktywnych, zapytanie z `LIMIT 10` przy `hnsw.iterative_scan = off` zwróciło **1 wiersz**, a przy ustawieniu domyślnym 10. `relaxed_order` może dać lepszy *recall* kosztem niedokładnej kolejności wyników. Przy warunku, który spełnia niewiele wierszy, szybsze bywa zwykłe posortowanie ich bez indeksu wektorowego.

## 2. Wyszukiwanie hybrydowe: FTS + `pgvector` z fuzją RRF

Wynik `ts_rank_cd` (dowolna liczba nieujemna) i odległość kosinusowa (od `0` do `2`) mają różne skale, więc ich suma nic nie znaczy. Często stosuje się **RRF (*Reciprocal Rank Fusion*)**, które sumuje odwrotności pozycji w obu rankingach:

$$\text{score}_{\text{RRF}}(d) = \frac{1}{k + \text{rank}_{\text{FTS}}(d)} + \frac{1}{k + \text{rank}_{\text{vec}}(d)}$$

gdzie stała $k = 60$ zmniejsza różnice między pierwszymi pozycjami. Całe wyszukiwanie to jedno zapytanie:

```sql
WITH pytanie AS (
    -- słowa połączone przez OR: wystarczy, że dokument zawiera część z nich
    SELECT replace(plainto_tsquery('simple', $1)::text, ' & ', ' | ')::tsquery AS q
),
fts AS (
    SELECT
        id,
        row_number() OVER (ORDER BY ts_rank_cd(tsv, q) DESC, id) AS ranga_fts
    FROM sip.baza_wiedzy, pytanie
    WHERE aktywny = true
      AND tsv @@ q
    ORDER BY ranga_fts
    LIMIT 30
),
semantyka AS (
    SELECT
        id,
        row_number() OVER (
            ORDER BY embedding <=> $2::vector
        ) AS ranga_vec
    FROM sip.baza_wiedzy
    WHERE aktywny = true
    ORDER BY embedding <=> $2::vector
    LIMIT 30
)
SELECT
    bw.id,
    bw.tytul,
    coalesce(1.0 / (60 + fts.ranga_fts), 0.0)
      + coalesce(1.0 / (60 + semantyka.ranga_vec), 0.0) AS rrf_score
FROM fts
FULL OUTER JOIN semantyka ON fts.id = semantyka.id
JOIN sip.baza_wiedzy bw ON bw.id = coalesce(fts.id, semantyka.id)
ORDER BY rrf_score DESC
LIMIT 10;
```

Dwa szczegóły części pełnotekstowej:

- `plainto_tsquery` i `websearch_to_tsquery` łączą słowa przez `AND`. Pytanie „jak dojechać na samolot” wymagałoby więc dokumentu, który zawiera wszystkie cztery słowa, i zwykle nic by nie znalazło. Stąd zamiana `&` na `|`: dokumenty z większą liczbą trafień i tak dostają wyższą rangę.
- `LIMIT 30` ma własne `ORDER BY`. Kolejność wewnątrz funkcji okna numeruje wiersze, ale nie gwarantuje, że `LIMIT` zostawi te najlepsze.

```mermaid
flowchart LR
    Q["Pytanie pasażera ($1 tekst + $2 wektor)"] --> FTS["CTE fts (GIN tsvector, top 30)"]
    Q --> VEC["CTE semantyka (HNSW pgvector, top 30)"]
    FTS --> RRF["FULL OUTER JOIN + RRF (1 / (60 + rank))"]
    VEC --> RRF
    RRF --> OUT["Top 10 spójnych wyników z bazy OLTP"]
```

## 3. Kiedy `pgvector` wystarcza, a kiedy osobna baza wektorowa?

`pgvector` pasuje, gdy wektory są częścią danych aplikacji: filtrujesz je po uprawnieniach (RLS), `tenant_id` lub `aktywny = true` i łączysz z innymi tabelami. Granicą jest pamięć, bo HNSW działa szybko, gdy indeks mieści się w RAM. Typ `halfvec` (liczby 16-bitowe) zmniejsza wektory o połowę. Osobną bazę wektorową (np. Qdrant, Milvus) rozważ, gdy indeks nie mieści się na jednej maszynie albo gdy wyszukiwanie zabiera zasoby zwykłym zapytaniom aplikacji.

## Ćwiczenia

1. Dlaczego przy łączeniu wyników z wyszukiwania pełnotekstowego i wektorowego lepiej użyć RRF (`1 / (60 + rank)`) niż bezpośredniego dodania `ts_rank + (1 - (embedding <=> $2))`?
2. Masz 2 miliony dokumentów z embeddingami `vector(1536)` (~12 GB samych wektorów), a indeks HNSW nie mieści się w RAM. Jaką funkcję nowszego `pgvector` możesz wykorzystać, aby zmniejszyć zużycie pamięci indeksu mniej więcej o połowę przy małej utracie jakości?

<details><summary>Rozwiązania referencyjne</summary>

1. `ts_rank_cd` oraz odległość kosinusowa mają różne rozkłady i skale (np. `ts_rank` może przyjmować wartości `0.01` lub `4.5` zależnie od długości zapytania, a odległość kosinusowa mieści się w `0..2`). W zwykłej sumie jedna metoda mogłaby zdominować drugą. RRF używa tylko **pozycji (rang)** w obu listach, więc nie zależy od skali. Traci przy tym informację, o ile lepszy był pierwszy wynik od drugiego.
2. Można użyć typu półprecyzyjnego **`halfvec(1536)`** (lub indeksu wyrażeniowego `USING hnsw ((embedding::halfvec(1536)) halfvec_cosine_ops)`) — zmniejsza rozmiar wektorów i grafu HNSW w RAM mniej więcej o połowę, zwykle przy małym wpływie na *recall*, a pełny `vector(1536)` można wciąż wykorzystać do ponownego przeliczenia (*rescoring*) top 50 kandydatów. W próbie na 5000 wektorów po 768 wymiarów indeks zmalał z 20 MB do 10 MB.

</details>

## Ściągawka

| Element `pgvector` | Zastosowanie |
|---|---|
| `vector(N)` / `halfvec(N)` | Przechowywanie embeddingów (32-bit vs 16-bit float) |
| `<=>`, `<->`, `<#>` | Odległość kosinusowa, L2, ujemny iloczyn skalarny |
| `USING hnsw (... vector_cosine_ops)` | Domyślny indeks ANN (działa od pustej tabeli, wysoki *recall*) |
| `hnsw.iterative_scan` (od 1.0 domyślnie `strict_order`) | Ochrona przed obcięciem wyników przy selektywnym `WHERE` |
| RRF (`1.0 / (60 + rank)`) | Połączenie rankingów FTS i `pgvector` w jednym zapytaniu SQL |

## Podsumowanie

1. `pgvector` pozwala wyszukiwać po znaczeniu w PostgreSQL, z tymi samymi transakcjami, backupami i RLS co reszta danych.
2. Zacznij od indeksu **HNSW** (z `halfvec` przy większej skali), a przy zapytaniach z filtrami `WHERE` sprawdź, czy `hnsw.iterative_scan` jest włączone.
3. Wyszukiwanie hybrydowe (FTS + wektory łączone przez RRF) znajduje i dokładne nazwy, i teksty o podobnym znaczeniu; trafność zmierz na własnym zbiorze pytań.

<!-- nawigacja -->

---

**Poprzedni moduł:** [1. TimescaleDB dla telemetrii GPS i szeregów czasowych](01-timescaledb-telemetria-gps.md) · **Następny moduł:** [3. Zaawansowany PostGIS: `pgRouting` i kafelki MVT](03-zaawansowany-postgis-routing-mvt.md) · [Spis treści](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)
