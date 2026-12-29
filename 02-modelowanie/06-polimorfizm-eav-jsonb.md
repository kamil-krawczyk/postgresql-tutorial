---
id: "6"
title: "Polimorfizm, EAV i JSONB"
difficulty: "advanced"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/05-hierarchie-kolejnosc.md"
---

# 6. Polimorfizm, EAV i `JSONB`

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [5. Hierarchie, drzewa i kolejność elementów](05-hierarchie-kolejnosc.md)
- **Cele nauki:**
  1. Modelować relacje polimorficzne (komunikat pasażerski dotyczący linii albo przystanku) **bez utraty więzów `FOREIGN KEY`** — wzorzec **Exclusive Arc** (`num_nonnulls(...) = 1`) oraz dedykowane tabele łączące `N:M`.
  2. Rozumieć, dlaczego para `(entity_type, entity_id)`, spotykana w ORM-ach, prowadzi do osieroconych rekordów.
  3. Zastępować nieczytelne tabele EAV kolumną **`JSONB`** dla niestandardowych parametrów urządzeń (`sip.tablice`).

---

W naszym Systemie Informacji Pasażerskiej dyspozytor publikuje komunikaty o utrudnieniach: czasem komunikat dotyczy konkretnej **linii** (`Objazd linii 175`), a czasem konkretnego **przystanku lub peronu** (`Wyłączenie peronu 1 na Dw. Centralnym`). Taką relację, wskazującą raz na jedną, a raz na inną tabelę, nazywa się **polimorficzną**. Wiele ORM-ów proponuje dla niej dwie kolumny: `entity_type text` i `entity_id bigint`. Ten moduł pokazuje, co się wtedy traci i czym to zastąpić.

Podobny kłopot pojawia się po drugiej stronie schematu: różne modele tablic przystankowych mają różne parametry i nie wiadomo z góry, jakie dojdą za rok. W obu przypadkach kusi rozwiązanie ogólne, czyli para kolumn „typ” i „identyfikator” albo tabela par „nazwa i wartość”. Działa od razu, a rachunek przychodzi później: wiersze wskazujące w próżnię, liczby zapisane jako tekst i zapytania, które trudno przeczytać. Zobaczysz, jak zapisać obie sytuacje tak, żeby reguł nadal pilnowała baza, i gdzie przebiega granica między zwykłą kolumną a dokumentem `JSONB`.

## 1. Jak to działa: Exclusive Arc (`num_nonnulls`) z pełnymi `FOREIGN KEY`

Na parze `(entity_type = 'przystanek', entity_id = 7)` **nie da się założyć klucza obcego w SQL**, ponieważ jedna kolumna `entity_id` nie może wskazywać warunkowo raz na tabelę `linie`, a raz na `przystanki`. Po usunięciu przystanku w tabeli komunikatów zostaje więc wiersz wskazujący na nieistniejący rekord, a baza tego nie zgłosi.

Gdy komunikat ma wskazywać **dokładnie jeden cel spośród kilku znanych typów**, zastosuj wzorzec **Exclusive Arc**: osobna kolumna `FOREIGN KEY` dla każdego dozwolonego celu i ograniczenie `CHECK` z funkcją **`num_nonnulls(...)`**, która zwraca liczbę argumentów różnych od `NULL`. Nazwa „wyłączny łuk” pochodzi z diagramów ERD, na których łuk spina kilka relacji i oznacza „dokładnie jedna z nich”.

Tak zbudowana jest tabela `sip.komunikaty` w [`sql/01-sip-pelny-schemat.sql`](sql/01-sip-pelny-schemat.sql):

```sql
CREATE TABLE sip.komunikaty (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tresc         text NOT NULL,
    linia_id      bigint REFERENCES sip.linie(id),
    przystanek_id bigint REFERENCES sip.przystanki(id),
    aktywny       boolean NOT NULL DEFAULT true,
    utworzono_o   timestamptz NOT NULL DEFAULT now(),
    CHECK (num_nonnulls(linia_id, przystanek_id) = 1)
);
```

Baza przyjmie tylko komunikat z jednym celem:

```sql
-- OK: dokładnie 1 cel (linia 175)
INSERT INTO sip.komunikaty (tresc, linia_id) VALUES ('Objazd przez Mokotów', 1);

-- BŁĄD: 0 celów (oba NULL)
INSERT INTO sip.komunikaty (tresc) VALUES ('Wiszący komunikat');

-- BŁĄD: 2 cele naraz
INSERT INTO sip.komunikaty (tresc, linia_id, przystanek_id) VALUES ('Sprzeczny cel', 1, 1);
```

Wynik z PostgreSQL 17:

```text
INSERT 0 1
ERROR:  new row for relation "komunikaty" violates check constraint "komunikaty_check"
DETAIL:  Failing row contains (5, Wiszący komunikat, null, null, t, 2026-12-19 21:35:00+00).
ERROR:  new row for relation "komunikaty" violates check constraint "komunikaty_check"
DETAIL:  Failing row contains (6, Sprzeczny cel, 1, 1, t, 2026-12-19 21:35:00+00).
```

Numery w komunikatach (5 i 6) wynikają z tego, że w tabeli są już trzy komunikaty startowe, a numer pobrany dla odrzuconego wiersza przepada.

Działają klucze obce i zwykłe `JOIN`, a indeksy częściowe (`WHERE linia_id IS NOT NULL`) zawierają tylko wiersze danego typu. Kosztem jest nowa kolumna i zmiana `CHECK` dla każdego kolejnego typu celu, więc przy kilkunastu typach wzorzec staje się niewygodny. Trzeba też wybrać `ON DELETE`: `SET NULL` naruszy tu warunek `= 1`, dlatego zostaje blokada usunięcia albo `CASCADE`.

## 2. Kiedy zamiast Exclusive Arc wybrać tabele łączące?

Exclusive Arc zakłada relację `1:N` (jeden komunikat → jeden cel). Jeśli wymaganie brzmi: *„jeden komunikat o wielkim maratonie dotyczy jednocześnie **8 linii autobusowych oraz 15 zamkniętych przystanków**”*, nie dodawaj tablic `linia_ids bigint[]` (elementów tablicy nie obejmie `FOREIGN KEY`). Utwórz dwie tabele łączące:

- `sip.komunikat_linie (komunikat_id REFERENCES komunikaty(id) ON DELETE CASCADE, linia_id REFERENCES linie(id), PRIMARY KEY (komunikat_id, linia_id))`
- `sip.komunikat_przystanki (komunikat_id REFERENCES komunikaty(id) ON DELETE CASCADE, przystanek_id REFERENCES przystanki(id), PRIMARY KEY (komunikat_id, przystanek_id))`

`ON DELETE CASCADE` stoi tylko po stronie komunikatu: gdy komunikat znika, jego powiązania nie mają już sensu. Po stronie linii i przystanku zostaje domyślne `NO ACTION`, więc nie usuniesz przystanku, o którym mówi któryś komunikat. Te tabele zastępują kolumny `linia_id` i `przystanek_id` w `komunikaty` razem z ich `CHECK`, więc nic już nie wymusza, żeby komunikat miał jakikolwiek cel. Wiersz bez powiązań w obu tabelach baza przyjmie, więc tego musi pilnować aplikacja albo trigger.

## 3. Hybryda relacyjna + `JSONB` zamiast antywzorca EAV

W mieście stoi 15 modeli elektronicznych tablic przystankowych (`sip.tablice`): jedne to proste wyświetlacze LED z parametrami `kolor` i `wiersze`, inne to ekrany LCD z `jasnosc_nit` i modułem głosowym `tts` dla osób niewidomych. Osobna kolumna na każdy parametr dałaby tabelę, w której większość pól jest pusta, a nowy model tablicy wymagałby migracji.

Jednym z rozwiązań jest **EAV** (*Entity-Attribute-Value*), czyli tabela `tablica_atrybuty(tablica_id, nazwa_parametru, wartosc_jako_tekst)`. Liczby i wartości logiczne stają się w nim tekstem, nie da się zapisać `CHECK` dla konkretnego parametru, a pobranie tablicy z pięcioma parametrami wymaga pięciu złączeń albo składania wyniku z pięciu wierszy.

W PostgreSQL lepiej sprawdza się **model hybrydowy**:

- **wspólny, stabilny rdzeń biznesowy** (klucz główny, `przystanek_id REFERENCES sip.przystanki(id)`, unikalny `kod`) to **zwykłe kolumny**,
- **zmienne parametry specyficzne dla modelu sprzętu** trafiają do kolumny **`parametry jsonb NOT NULL DEFAULT '{}'::jsonb`** (z opcjonalnym `CHECK (jsonb_typeof(parametry) = 'object')`). Indeks `GIN` dodaj wtedy, gdy wyszukujesz po parametrach, bo spowalnia zapis.

**`JSONB`** to typ przechowujący dokument JSON w postaci binarnej: baza rozumie jego strukturę, potrafi sięgać do pól i je indeksować. **Indeks `GIN`** to indeks „odwrócony”, który dla każdego klucza i wartości pamięta, w których wierszach występują, podobnie jak skorowidz haseł w książce. Trzy operatory, których będziesz używać najczęściej:

```sql
SELECT kod, parametry->>'typ_matrycy' AS typ, parametry->>'wiersze' AS wiersze
FROM sip.tablice
ORDER BY kod;                                  -- ->> wyjmuje pole jako tekst

SELECT kod FROM sip.tablice
WHERE parametry @> '{"tts": true}'
ORDER BY kod;                                  -- @> "dokument zawiera"; korzysta z GIN

UPDATE sip.tablice
SET parametry = parametry || '{"kolor": "biały"}'
WHERE kod = 'TAB-CENTR-02';                    -- || dokleja lub nadpisuje klucze
```

Pierwsze zapytanie dla tablicy LCD pokaże pustą kolumnę `wiersze`, bo jej dokument nie ma takiego klucza. Brak klucza to `NULL`, nie błąd. Drugie zwróci `TAB-CENTR-01` i `TAB-CENTR-02`.

```sql
CREATE TABLE sip.tablice (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    przystanek_id bigint NOT NULL REFERENCES sip.przystanki(id),
    kod           text NOT NULL UNIQUE,
    parametry     jsonb NOT NULL DEFAULT '{}'::jsonb,
    CHECK (jsonb_typeof(parametry) = 'object')
);
```

> **Pułapka:** nie umieszczaj kluczy obcych (np. `przystanek_id`) w dokumencie `JSONB`. Tracisz `FOREIGN KEY` i statystyki, na podstawie których planer szacuje liczbę wierszy, a złączenie wymaga rzutowania i indeksu na wyrażeniu. Literówki w nazwie klucza (`jasnosc_nitt`) baza też nie zgłosi.

## Ćwiczenia

1. **Komunikat ogólnomiejski:** jak zmienisz warunek `CHECK (num_nonnulls(linia_id, przystanek_id) = 1)`, aby dopuścić trzeci przypadek: komunikat globalny dotyczący **całej sieci komunikacyjnej** (gdy zarówno `linia_id`, jak i `przystanek_id` są `NULL`), nadal blokując jednoczesne wypełnienie obu?
2. **Walidacja typu pola wewnątrz `JSONB`:** chcesz w tabeli `sip.tablice` zagwarantować ograniczeniem `CHECK`, że jeśli klucz `tts` jest obecny w `parametry`, to musi być wartością logiczną (`true`/`false`), a nie napisem `"tak"`. Napisz taki `CHECK`.

<details><summary>Rozwiązania referencyjne</summary>

1. Zamień `= 1` na `<= 1`:
   ```sql
   CHECK (num_nonnulls(linia_id, przystanek_id) <= 1)
   ```
   Bezpieczniej dodać kolumnę `cala_siec boolean NOT NULL DEFAULT false` i wymagać `num_nonnulls(linia_id, przystanek_id, nullif(cala_siec, false)) = 1`. Wtedy brak celu przez pomyłkę nadal jest błędem, a nie komunikatem dla całej sieci.
2. Funkcja `jsonb_typeof` zwraca `'boolean'`, gdy klucz istnieje i ma typ logiczny, lub `NULL`, gdy klucza nie ma:
   ```sql
   CHECK ( NOT (parametry ? 'tts') OR jsonb_typeof(parametry->'tts') = 'boolean' )
   ```

</details>

## Ściągawka

| Problem modelowania | Dobre rozwiązanie w PostgreSQL | Czego unikać |
|---|---|---|
| Rekord wskazuje na 1 z $K$ różnych tabel | **Exclusive Arc**: osobne kolumny FK + `CHECK (num_nonnulls(...) = 1)` | Para `(entity_type, entity_id)` bez `FOREIGN KEY` |
| Rekord wiąże wiele wierszy z $K$ różnych tabel | Osobne tabele łączące (`komunikat_linie`, `komunikat_przystanki`) | Tablice `bigint[]` bez `FOREIGN KEY` |
| Różne warianty sprzętu mają inne opcjonalne cechy | Rdzeń w kolumnach relacyjnych + `parametry jsonb` z `GIN` | Tabela EAV `(id, klucz, wartosc_text)` |

## Podsumowanie

1. Para `(type, id)` wyklucza `FOREIGN KEY`. Exclusive Arc z `num_nonnulls(...) = 1` zachowuje integralność, gdy możliwych celów jest kilka.
2. Gdy jedna encja może odnosić się do wielu linii i wielu przystanków naraz, stosuj dedykowane tabele łączące.
3. `JSONB` przeznacz na zmienne atrybuty urządzeń, a relacje i główne pola wyszukiwania trzymaj w zwykłych kolumnach.

<!-- nawigacja -->

---

**Poprzedni moduł:** [5. Hierarchie, drzewa i kolejność elementów](05-hierarchie-kolejnosc.md) · **Następny moduł:** [7. Antywzorce projektowe w relacyjnych bazach danych](07-antywzorce.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
