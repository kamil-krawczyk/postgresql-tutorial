---
id: "9"
title: "Partycjonowanie tabel i retencja dużych danych"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/08-optymalizacja-aplikacji.md"
---

# 9. Partycjonowanie tabel i retencja dużych danych

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [8. Optymalizacja typowych problemów aplikacyjnych](08-optymalizacja-aplikacji.md)
- **Cele nauki:**
  1. Projektować deklaratywne partycjonowanie zakresowe (**`PARTITION BY RANGE`**) dla strumieni telemetrii (`sip.pozycje_pojazdow`).
  2. Rozumieć ograniczenie unikalności w tabelach partycjonowanych (klucz partycjonowania musi wchodzić w skład `PRIMARY KEY`) oraz mechanizm *partition pruning*.
  3. Realizować politykę retencji danych (np. 90 dni historii GPS) przez `DETACH PARTITION` / `DROP TABLE` zamiast `DELETE` milionów wierszy.

---

Flota 1 500 autobusów i tramwajów wysyła pozycję GPS co 5 sekund: to **26 milionów wierszy dziennie**, czyli blisko **800 milionów wierszy miesięcznie**. Po roku zapisów do jednej tabeli jej indeksy B-Tree nie mieszczą się w pamięci, a usunięcie danych sprzed 90 dni poleceniem `DELETE FROM pozycje WHERE zarejestrowano_o < ...` zapisuje gigabajty **WAL** (dziennika, do którego trafia każda zmiana) i zostawia **martwe wiersze**: `DELETE` tylko oznacza wiersz jako usunięty, a miejsce po nim musi później posprzątać `autovacuum`. Zwolnione miejsce zwykle nie wraca do systemu operacyjnego.

**Partycjonowanie** dzieli jedną tabelę logiczną na wiele fizycznych, np. po jednej na miesiąc. Zapytania nadal używają jednej nazwy, a stary miesiąc usuwa się w całości.

W module zadeklarujesz partycje po czasie, sprawdzisz, dokąd trafia wiersz z granicy miesiąca, i usuniesz stary miesiąc bez `DELETE`. Partycjonowanie ma też koszty: ogranicza klucze unikalne i potrafi spowolnić zapytania, które nie podają klucza partycjonowania. Na końcu rozstrzygniesz więc, kiedy lepiej go nie stosować.

## 1. Jak działa `PARTITION BY RANGE` na `sip.pozycje_pojazdow`

Tabela nadrzędna (`sip.pozycje_pojazdow`) nie przechowuje własnych wierszy: kieruje `INSERT` i `SELECT` do tabel potomnych (partycji miesięcznych, np. `sip.pozycje_2026_11`, `sip.pozycje_2026_12`), tak jak w naszym [`sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql):

```sql
CREATE TABLE sip.pozycje_pojazdow (
    id               bigint GENERATED ALWAYS AS IDENTITY,
    pojazd_id        bigint NOT NULL,
    linia_id         bigint NOT NULL,
    zarejestrowano_o timestamptz NOT NULL,
    opoznienie_sec   integer NOT NULL DEFAULT 0,
    -- Klucz partycjonowania MUSI być częścią PRIMARY KEY / UNIQUE!
    PRIMARY KEY (id, zarejestrowano_o)
) PARTITION BY RANGE (zarejestrowano_o);

-- Partycje mają przedziały półotwarte [FROM, TO) — jak daterange!
CREATE TABLE sip.pozycje_2026_11
    PARTITION OF sip.pozycje_pojazdow
    FOR VALUES FROM ('2026-11-01 00:00+00') TO ('2026-12-01 00:00+00');

CREATE TABLE sip.pozycje_2026_12
    PARTITION OF sip.pozycje_pojazdow
    FOR VALUES FROM ('2026-12-01 00:00+00') TO ('2027-01-01 00:00+00');

-- Indeks założony na tabeli głównej automatycznie tworzy się na obecnych i przyszłych partycjach!
CREATE INDEX idx_pozycje_ts_brin
    ON sip.pozycje_pojazdow USING brin (zarejestrowano_o);
```

Przedział półotwarty `[FROM, TO)` zawiera dolną granicę, a nie zawiera górnej, więc ta sama chwila `2026-12-01 00:00+00` może być końcem listopada i początkiem grudnia bez nakładania się. Do której partycji trafił wiersz, pokazuje ukryta kolumna `tableoid`:

```sql
INSERT INTO sip.pozycje_pojazdow (pojazd_id, linia_id, zarejestrowano_o)
VALUES (1, 1, '2026-11-30 23:59+00'), (1, 1, '2026-12-01 00:00+00');

SELECT tableoid::regclass AS partycja, zarejestrowano_o
FROM sip.pozycje_pojazdow
WHERE zarejestrowano_o < '2026-12-02'
ORDER BY zarejestrowano_o;
```

```text
    partycja     |    zarejestrowano_o
-----------------+------------------------
 pozycje_2026_11 | 2026-11-30 23:59:00+00
 pozycje_2026_12 | 2026-12-01 00:00:00+00
(2 rows)
```

Granice są tu podane w UTC, więc „grudzień” zaczyna się w Warszawie 1 grudnia o 1:00. Dla retencji nie ma to znaczenia, ale trzeba o tym pamiętać w raportach miesięcznych.

### Dwie ogromne korzyści w produkcji

1. **Mniejsze indeksy i *partition pruning*:** bieżąca partycja ma ułamek rozmiaru całej rocznej historii, a każde zapytanie zawierające w `WHERE` zakres `zarejestrowano_o` (jak widzieliśmy w `EXPLAIN ANALYZE` w module 7) pomija pozostałe partycje.
2. **Tania retencja danych:** gdy mija 90 dni, partycji sierpniowej nie czyścisz przez `DELETE`. Odpinasz ją, nie blokując odczytów ani zapisów pozostałych partycji, i usuwasz jej pliki:
   ```sql
   ALTER TABLE sip.pozycje_pojazdow
       DETACH PARTITION sip.pozycje_2026_08 CONCURRENTLY;

   -- Tu możesz jeszcze spokojnie zarchiwizować odpiętą tabelę do Parquet/S3 lub pg_dump, a potem:
   DROP TABLE sip.pozycje_2026_08;
   ```
   Nie powstają martwe wiersze, `VACUUM` nie ma nic do zrobienia, a miejsce wraca do systemu operacyjnego. `DETACH ... CONCURRENTLY` nie działa wewnątrz transakcji ani w tabeli, która ma partycję `DEFAULT`. Przy partycjach miesięcznych retencja też jest miesięczna: dane znikają, gdy cały miesiąc przekroczy 90 dni.

> **Pułapka (brak utworzonej partycji na przyszły miesiąc zatrzymuje zapisy):** bez partycji `sip.pozycje_2027_01` od `2027-01-01 00:00:00` UTC każdy `INSERT` kończy się błędem `no partition of relation "pozycje_pojazdow" found for row`. Partycje tworzy zwykle zaplanowane zadanie (lub `pg_partman`) z wyprzedzeniem 2–3 miesięcy, a alert sprawdza, czy następna już istnieje. Partycja awaryjna `DEFAULT` przyjmie takie wiersze, ale wyklucza `DETACH CONCURRENTLY` i utrudnia dodanie brakującej partycji (ćwiczenie 2).

## 2. Kiedy NIE partycjonować tabeli?

Partycjonowanie nie zastępuje indeksu. Nie ma sensu w tabelach mających kilkaset tysięcy czy kilka milionów wierszy (np. `sip.przystanki`, `sip.kursy`), które mieszczą się w pamięci i nie wymagają usuwania starych miesięcy. Zapytania, które *nie* podają klucza partycjonowania (`WHERE id = 42` bez `zarejestrowano_o`), muszą zaglądać do indeksu **każdej partycji z osobna** (w planie widać to jako węzeł `Append` z osobnym skanem każdej z nich), więc zbyt drobne partycjonowanie (np. 1000 partycji dziennych zamiast 12 miesięcznych) spowolni planowanie. Unikalności samego `id` baza też już nie pilnuje, a klucz obcy z innej tabeli musi wskazywać parę `(id, zarejestrowano_o)`.

## Ćwiczenia

1. **Dlaczego `PRIMARY KEY (id)` nie przejdzie?** Wyjaśnij, dlaczego PostgreSQL zabrania zadeklarowania samego `PRIMARY KEY (id)` na tabeli `PARTITION BY RANGE (zarejestrowano_o)` i wymaga `PRIMARY KEY (id, zarejestrowano_o)`.
2. **Pułapka zapełnionej partycji `DEFAULT`:** istnieje awaryjna partycja `CREATE TABLE sip.pozycje_default PARTITION OF sip.pozycje_pojazdow DEFAULT;`. Nikt nie utworzył `pozycje_2027_01` i przez dwa dni stycznia wpadło do `pozycje_default` 5 milionów styczniowych wierszy. Co się stanie przy próbie wykonania `CREATE TABLE sip.pozycje_2027_01 PARTITION OF sip.pozycje_pojazdow FOR VALUES FROM ('2027-01-01') TO ('2027-02-01')`?

<details><summary>Rozwiązania referencyjne</summary>

1. Każda partycja ma swój własny, niezależny lokalny indeks B-Tree (PostgreSQL nie ma indeksu wspólnego dla wszystkich partycji; utrudniałby on szybkie `DETACH` / `DROP PARTITION`). Gdyby klucz unikalności nie zawierał `zarejestrowano_o`, baza nie mogłaby zagwarantować unikalności `id` jednym sprawdzeniem we właściwej partycji docelowej.
2. PostgreSQL odrzuci utworzenie nowej partycji błędem `updated partition constraint for default partition "pozycje_default" would be violated by some row`, ponieważ wiersze z tego zakresu dat są już w `pozycje_default`. Trzeba je najpierw przenieść z `pozycje_default`, zwykle w jednej transakcji: utworzyć zwykłą tabelę, przenieść do niej wiersze i dołączyć ją przez `ATTACH PARTITION`. Dlatego alert powinien reagować, gdy w `pozycje_default` pojawi się choć jeden wiersz.

</details>

## Ściągawka

| Operacja / zasada | Wzorzec w PostgreSQL 17 |
|---|---|
| Deklaracja tabeli czasowej | `PARTITION BY RANGE (zarejestrowano_o)` + `PRIMARY KEY (id, zarejestrowano_o)` |
| Zakres pojedynczej partycji | `FOR VALUES FROM ('2026-12-01 00:00+00') TO ('2027-01-01 00:00+00')` |
| Odpięcie starego miesiąca bez blokowania ruchu | `ALTER TABLE ... DETACH PARTITION ... CONCURRENTLY;` → `DROP TABLE ...;` |
| Warunek dla *partition pruning* | W `WHERE` musi być ograniczenie na kolumnę `zarejestrowano_o` |
| Rozsądna liczba partycji | Kilkanaście–kilkadziesiąt (np. miesięczne lub tygodniowe), nie tysiące |

## Podsumowanie

1. Stosuj `PARTITION BY RANGE` dla wielomilionowych tabel telemetrycznych i logów zdarzeń, gdzie dane starzeją się z czasem i wymagają regularnej retencji.
2. Odpinanie i usuwanie całych partycji (`DETACH PARTITION CONCURRENTLY` + `DROP TABLE`) usuwa stare dane bez martwych wierszy i pracy dla `VACUUM`.
3. Zautomatyzuj tworzenie przyszłych partycji z wyprzedzeniem i podawaj klucz partycjonowania w `WHERE`, bo bez niego zapytanie sprawdza każdą partycję.

<!-- nawigacja -->

---

**Poprzedni moduł:** [8. Optymalizacja typowych problemów aplikacyjnych](08-optymalizacja-aplikacji.md) · **Następna część:** [4. Transakcje, migracje i integracja z Go](../04-transakcje-i-integracja/01-transakcje-izolacja.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
