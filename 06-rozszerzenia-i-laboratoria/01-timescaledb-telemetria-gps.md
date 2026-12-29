---
id: "1"
title: "TimescaleDB dla telemetrii GPS i szeregów czasowych"
difficulty: "advanced"
section: "06-rozszerzenia-i-laboratoria"
prerequisites:
  - "03-zaawansowany-sql/09-partycjonowanie.md"
  - "05-internals-i-ha/10-upgrades-hardening.md"
---

# 1. TimescaleDB dla telemetrii GPS i szeregów czasowych

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [9. Partycjonowanie tabel i retencja dużych danych](../03-zaawansowany-sql/09-partycjonowanie.md) oraz [część 5](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
- **Cele nauki:**
  1. Zrozumieć, jak **TimescaleDB** rozszerza PostgreSQL o ***hypertables***, automatyczne *chunki* i **kompresję kolumnową**.
  2. Tworzyć przyrostowo odświeżane ***continuous aggregates*** oraz automatyczne **polityki retencji** zamiast ręcznego `DROP TABLE`.
  3. Wybierać między **TimescaleDB** a natywnym partycjonowaniem PostgreSQL (`PARTITION BY RANGE`).

---

W systemie SIP flota 1500 pojazdów raportujących pozycję GPS co 5 sekund generuje ponad **25 milionów wierszy dziennie** (ok. 780 milionów miesięcznie). W [module 9 części 3](../03-zaawansowany-sql/09-partycjonowanie.md) opisane jest natywne partycjonowanie `RANGE`, które pozwala szybko usuwać stare dane. Dane nadal leżą jednak w formacie wierszowym, z nagłówkiem ok. 24 bajtów na każdy wiersz, a agregaty trzeba przeliczać samodzielnie. Oba braki uzupełnia rozszerzenie **TimescaleDB**.

Przy takim tempie liczy się już nie tylko szybkie usuwanie starych danych. Dochodzi pytanie, ile miejsca zajmuje rok historii i jak długo trwa raport o opóźnieniach, który za każdym razem czyta miliony surowych wierszy. Zespół dopisuje wtedy własne tabele z podsumowaniami i zadania, które je uzupełniają, i sam musi pamiętać o pomiarach przychodzących z opóźnieniem. W module zobaczysz, jak TimescaleDB dzieli tabelę, kompresuje starsze dane i utrzymuje agregaty, a na końcu porównasz to z natywnym partycjonowaniem, bo rozszerzenie ma też cenę: dodatkową zależność i ograniczenia licencyjne.

*(Przykłady sprawdzono na TimescaleDB 2.32 z obrazu `timescale/timescaledb:latest-pg17`, który uruchamiasz w Podmanie zamiast `postgres:17`. Na produkcji użyj konkretnej wersji zamiast `latest`.)*

## 1. Jak to działa: *Hypertables* i automatyczne *chunki*

**Hypertable** to logiczna tabela PostgreSQL (widzisz ją jak zwykłą tabelę w SQL i `pgx`), którą TimescaleDB automatycznie dzieli na podtabele nazywane **chunkami** według przedziału czasu (np. `1 day`).

```mermaid
flowchart LR
    APP["Aplikacja Go (INSERT / SELECT)"] --> HT["sip.telemetria_gps (Hypertable)"]
    HT --> C1["Chunk 2026-12-25 (skompresowany kolumnowo)"]
    HT --> C2["Chunk 2026-12-26 (skompresowany kolumnowo)"]
    HT --> C3["Chunk 2026-12-27 (aktywny, wierszowy)"]
    HT --> CA["Continuous Aggregate: opoznienia_godzinowe"]
```

Po co dzielić tabelę na kawałki? Zapytanie o ostatnią godzinę czyta tylko najnowszy *chunk*, jego indeksy mieszczą się w pamięci, a stare dane usuwa się całymi plikami. To ta sama idea co partycje, tylko bez ręcznego ich tworzenia.

Uruchomienie obrazu w Podmanie i utworzenie hypertable dla telemetrii GPS (z bazą łączysz się przez `podman exec -it pg-timescale psql -U postgres`):

```console
$ podman run -d --name pg-timescale \
    -e POSTGRES_PASSWORD=postgres -p 55433:5432 \
    docker.io/timescale/timescaledb:latest-pg17
```

```sql
CREATE EXTENSION IF NOT EXISTS timescaledb;
CREATE SCHEMA IF NOT EXISTS sip;

CREATE TABLE sip.telemetria_gps (
    zarejestrowano_o timestamptz NOT NULL,
    pojazd_id        integer NOT NULL,
    linia_id         integer NOT NULL,
    lat              double precision NOT NULL,
    lon              double precision NOT NULL,
    predkosc_kmh     smallint NOT NULL,
    opoznienie_sec   integer NOT NULL
);

SELECT create_hypertable(
    'sip.telemetria_gps',
    by_range('zarejestrowano_o', INTERVAL '1 day')
);

CREATE INDEX idx_telemetria_pojazd_czas
    ON sip.telemetria_gps (pojazd_id, zarejestrowano_o DESC);
```

Klucz główny i indeksy `UNIQUE` hypertable muszą zawierać kolumnę czasu, tak jak w natywnym partycjonowaniu. Sam numer zdarzenia nie może więc być unikalny w całej tabeli.

## 2. Kompresja kolumnowa (oszczędność 80–90% dysku)

W formacie wierszowym obok siebie leżą wszystkie kolumny jednego pomiaru. W kolumnowym leżą obok siebie tysiące wartości jednej kolumny, a kolejne czasy czy pozycje tego samego pojazdu różnią się niewiele, więc dają się zapisać jako małe różnice. TimescaleDB łączy **przechowywanie wierszowe i kolumnowe**:
- Najnowsze *chunki* (np. z ostatnich 24 godzin) pozostają w zwykłym formacie wierszowym PostgreSQL, odpowiednim dla `INSERT` i pojedynczych poprawek.
- Starsze *chunki* TimescaleDB zamienia w tle na **format kolumnowy** (grupowany po `segmentby = 'pojazd_id'` i sortowany po `orderby = 'zarejestrowano_o DESC'`), stosując kodowanie różnicowe (*delta-of-delta*) dla znaczników czasu, Gorilla dla liczb zmiennoprzecinkowych i Simple-8b dla całkowitych.

Dla danych GPS (gdzie `pojazd_id` i `linia_id` powtarzają się, a `lat`/`lon` zmieniają się płynnie co 5 sekund) dokumentacja podaje oszczędności rzędu **90%**. Na wygenerowanych 864 tys. pomiarów (100 pojazdów, 10 dni, losowe prędkości i opóźnienia) skompresowane *chunki* zmalały w tym teście z 95 MB do 9,5 MB. Wynik zależy od danych, więc zmierz go na swoich (`hypertable_compression_stats`). Poprawianie i dopisywanie wierszy w skompresowanych *chunkach* jest możliwe, ale wolniejsze; ma to znaczenie, gdy pojazdy dosyłają dane z opóźnieniem. W nowszych wersjach ta funkcja nazywa się *columnstore*, a nazwy z przykładu działają dla zgodności.

```sql
ALTER TABLE sip.telemetria_gps SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'pojazd_id',
    timescaledb.compress_orderby = 'zarejestrowano_o DESC'
);

-- Automatycznie kompresuj chunki starsze niż 2 dni:
SELECT add_compression_policy('sip.telemetria_gps', INTERVAL '2 days');
```

## 3. *Continuous Aggregates* i polityki retencji

Zwykły `MATERIALIZED VIEW` w PostgreSQL przy każdym `REFRESH` przelicza całe zapytanie od początku. **Continuous Aggregate** w TimescaleDB pamięta, które przedziały czasu się zmieniły, i **przelicza tylko nowe lub zmienione przedziały**. Bieżącą, niezamkniętą godzinę widok pokaże dopiero z opcją `materialized_only = false`, która dolicza najnowsze dane przy każdym zapytaniu:

`time_bucket('1 hour', ...)` zaokrągla czas w dół do pełnej godziny, więc wszystkie pomiary z jednej godziny i linii dają jeden wiersz. Polityki poniżej to zadania, które TimescaleDB sam uruchamia w tle według harmonogramu:

```sql
CREATE MATERIALIZED VIEW sip.opoznienia_godzinowe
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 hour', zarejestrowano_o) AS godzina,
    linia_id,
    count(*) AS probek,
    round(avg(opoznienie_sec)::numeric, 1) AS sr_opoznienie_sec,
    max(opoznienie_sec) AS max_opoznienie_sec
FROM sip.telemetria_gps
GROUP BY godzina, linia_id
WITH NO DATA;

-- Odświeżaj automatycznie co 15 minut ostatnie 3 godziny:
SELECT add_continuous_aggregate_policy('sip.opoznienia_godzinowe',
    start_offset => INTERVAL '3 hours',
    end_offset   => INTERVAL '1 minute',
    schedule_interval => INTERVAL '15 minutes'
);

-- Automatycznie usuwaj surowe dane GPS starsze niż 90 dni (bez VACUUM bloat!):
SELECT add_retention_policy('sip.telemetria_gps', INTERVAL '90 days');
```

Trzy skutki tej konfiguracji:

- `WITH NO DATA` i polityka z ostatnich 3 godzin nie obejmują starszych danych. Historię wypełnij raz przez `CALL refresh_continuous_aggregate('sip.opoznienia_godzinowe', NULL, now() - INTERVAL '3 hours');`.
- Pomiary spóźnione o więcej niż 3 godziny nie trafią do agregatu. Dobierz `start_offset` do realnych opóźnień.
- Agregaty zostają po usunięciu surowych danych, o ile odświeżanie nie obejmie okresu starszego niż retencja: przeliczenie pustego okresu usunie także agregat.

## 4. TimescaleDB vs natywne partycjonowanie PostgreSQL

Obie drogi dzielą tabelę po czasie, więc stare dane usuwa się w nich podobnie tanio. Różnica zaczyna się tam, gdzie potrzebna jest kompresja i gotowe agregaty, a kończy na pytaniu, czy dostawca bazy w ogóle pozwala zainstalować rozszerzenie.

| Kryterium | Natywne `PARTITION BY RANGE` | TimescaleDB |
|---|---|---|
| Licencja i zależności | Część PostgreSQL (działa w każdym hostingu) | Rozszerzenie (kompresja i polityki są na licencji TSL, której wielu dostawców chmury nie oferuje) |
| Zarządzanie partycjami | Ręczne lub przez `pg_partman` | Automatyczne (*hypertables* + `add_retention_policy`) |
| Kompresja kolumnowa | Brak (tylko wierszowy TOAST) | Tak |
| Przyrostowe widoki zmaterializowane | Brak (tylko pełny `REFRESH`) | Tak (*Continuous Aggregates*) |
| Kiedy wybrać | Prosta retencja logów/zdarzeń, wymóg PostgreSQL bez rozszerzeń | Duża telemetria IoT/GPS, metryki, miliardy wierszy szeregów czasowych |

> **Pułapka (dobór `segmentby`):** Jeśli w `timescaledb.compress_segmentby` podasz kolumnę o bardzo wysokiej kardynalności (np. `uuid` pojedynczego zdarzenia zamiast `pojazd_id`), każdy segment będzie miał po 1 wierszu, więc kompresja nic nie da, a zapytania zwolnią. `segmentby` wybieraj tak, by w jednym chunku na każdą wartość przypadało co najmniej kilkaset–kilka tysięcy wierszy (i by pasowało do głównego filtra `WHERE`).

## Ćwiczenia

1. Jaką kolumnę (lub parę kolumn) warto wybrać do `compress_segmentby` dla tabeli `sip.telemetria_gps`, jeśli 95% zapytań aplikacji filtruje po `pojazd_id` i zakresie czasu, a tylko 5% po `linia_id`?
2. Dlaczego `add_retention_policy` nie generuje *table bloatu* ani obciążenia `autovacuum` w przeciwieństwie do `DELETE FROM sip.telemetria_gps WHERE zarejestrowano_o < now() - INTERVAL '90 days'`?

<details><summary>Rozwiązania referencyjne</summary>

1. Wybierz `compress_segmentby = 'pojazd_id'` oraz `compress_orderby = 'zarejestrowano_o DESC'`. Dzięki temu każdy pojazd ma w skompresowanym chunku własny blok kolumnowy, a zapytanie o trasę pojedynczego pojazdu dekompresuje tylko jego segment, pomijając resztę floty. Zapytania po `linia_id` są wtedy wolniejsze, bo muszą zdekompresować więcej danych.
2. `add_retention_policy` usuwa całe stare *chunki* przez operację `DROP TABLE` (usunięcie pliku), zamiast oznaczać miliony pojedynczych krotek jako martwe w MVCC.

</details>

## Ściągawka

| Funkcja / pojęcie TimescaleDB | Zastosowanie |
|---|---|
| `create_hypertable(..., by_range('kolumna', INTERVAL '1 day'))` | Automatyczne dzielenie tabeli na czasowe *chunki* |
| `timescaledb.compress` + `compress_segmentby` | Kompresja kolumnowa starych *chunków* |
| `time_bucket('1 hour', kolumna)` | Grupowanie szeregów czasowych w równe okna |
| `WITH (timescaledb.continuous)` | Przyrostowo odświeżany widok zmaterializowany |
| `add_retention_policy` | Automatyczne usuwanie przestarzałych *chunków* bez bloatu |

## Podsumowanie

1. TimescaleDB pozwala obsłużyć miliardy wierszy telemetrii GPS w PostgreSQL, bez osobnej bazy szeregów czasowych.
2. Połączenie *hypertables*, kompresji kolumnowej i *continuous aggregates* zmniejsza zużycie dysku i pozwala raportom czytać gotowe agregaty.
3. Wybieraj natywne partycjonowanie (z `pg_partman`), gdy potrzebujesz tylko usuwania starych danych.

<!-- nawigacja -->

---

**Poprzednia część:** [5. Internals, wysoka dostępność i diagnostyka](../05-internals-i-ha/10-upgrades-hardening.md) · **Następny moduł:** [2. `pgvector` i wyszukiwanie hybrydowe (FTS + wektory)](02-pgvector-wyszukiwanie-hybrydowe.md) · [Spis treści](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)
