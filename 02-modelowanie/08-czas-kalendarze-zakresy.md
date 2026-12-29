---
id: "8"
title: "Czas, kalendarze i zakresy dat (daterange, tstzrange)"
difficulty: "advanced"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/07-antywzorce.md"
---

# 8. Czas, kalendarze i zakresy dat (`daterange`, `tstzrange`)

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [7. Antywzorce projektowe w relacyjnych bazach danych](07-antywzorce.md)
- **Cele nauki:**
  1. Zastępować dwie luźne kolumny `(wazne_od, wazne_do)` jednym typem zakresowym **`daterange` / `tstzrange`** (przedziały półotwarte `[od, do)`).
  2. Blokować na poziomie bazy nakładające się okresy rozkładów za pomocą **`EXCLUDE USING gist`** (`btree_gist`).
  3. Zbudować kalendarz komunikacyjny inspirowany **GTFS** (`sip.kalendarze` + `sip.wyjatki_kalendarza`) obsługujący święta i dni specjalne.

---

Okres obowiązywania zwykle zapisuje się w dwóch kolumnach: `wazne_od date` oraz `wazne_do date` (często z `NULL` oznaczającym „do odwołania”). Każde zapytanie o nakładanie się okresów wymaga wtedy warunku `WHERE (a_od <= b_do OR b_do IS NULL) AND (a_do >= b_od OR a_do IS NULL)`, a zwykły `UNIQUE` nie zabroni wpisania dwóch kolidujących cenników lub rozkładów na ten sam tydzień.

Taki warunek łatwo napisać prawie dobrze: wystarczy pomylić `<=` z `<` albo zapomnieć o którymś `NULL`, żeby błąd ujawnił się tylko w dniu zmiany rozkładu. PostgreSQL ma do tego **typy zakresowe (*range types*)**, w których cały przedział jest jedną wartością, oraz więzy wykluczania **`EXCLUDE USING gist`**, poznane w części 1 (moduł 3).

Przy rozkładach jazdy to codzienność: zimowy rozkład zastępuje jesienny, w święta obowiązuje inny, a planista przygotowuje kolejny, zanim obecny przestanie działać. Dwa rozkłady tej samej linii ważne w ten sam dzień oznaczają dwie różne godziny na tej samej tablicy. Zobaczysz więc, jak zapisać okres jedną wartością, jak pozwolić bazie odrzucić kolizję i jak z dwóch tabel kalendarza odczytać, co kursuje w wybranym dniu, także gdy święto wypada w środku tygodnia.

## 1. Jak działają `daterange`, przedziały półotwarte `[od, do)` i `EXCLUDE USING gist`

W PostgreSQL typ `daterange` (zakres dat) oraz `tstzrange` (zakres znaczników czasu ze strefą) przechowują początek, koniec oraz informację o domknięciu nawiasów w jednej kolumnie:

Zapis czyta się jak w matematyce: nawias kwadratowy oznacza, że granica należy do zakresu, a okrągły, że nie. Dla dat PostgreSQL sam sprowadza zakres do postaci `[)`: wpisane `'[2026-09-01,2026-12-31]'` odczytasz jako `[2026-09-01,2027-01-01)`. Granice wyjmują funkcje `lower()` i `upper()`.

- Stosuj konwencję **przedziałów lewostronnie domkniętych, prawostronnie otwartych `[od, do)`**:
  - rozkład jesienny `'[2026-09-01, 2027-01-01)'` obejmuje każdy dzień od 1 września włącznie do 31 grudnia włącznie, 1 stycznia już do niego nie należy,
  - kolejny rozkład zimowy `'[2027-01-01, 2027-04-01)'` styka się z nim na granicy `'2027-01-01'` — **bez jednodniowej dziury i bez jednodniowego konfliktu nakładania (`&&`)**.
- Najczęściej potrzebne operatory i funkcje:
  - **`okres @> DATE '2026-12-25'`** — czy data zawiera się w zakresie?
  - **`okres_a && okres_b`** — czy dwa zakresy mają choć jeden wspólny punkt (nakładają się)?
  - **`NOT isempty(okres)`** — chroni przed pustym zakresem, np. `[2026-09-01, 2026-09-01)`. Zakres z końcem wcześniejszym niż początek odrzuca sam typ zakresowy.

Konwencję `[)` widać przy zderzeniu dwóch kolejnych okresów: dla `[2026-09-01,2027-01-01)` i `[2027-01-01,2027-04-01)` operator `&&` zwraca fałsz, a gdyby pierwszy był domknięty z obu stron, `[2026-09-01,2027-01-01]`, zwróciłby prawdę, bo 1 stycznia należałby do obu.

Żeby dla jednej linii nie dało się opublikować dwóch nakładających się rozkładów, włączamy rozszerzenie **`btree_gist`** i deklarujemy więz **`EXCLUDE USING gist`**:

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- Fragment z naszego sql/01-sip-pelny-schemat.sql:
CREATE TABLE sip.wersje_rozkladu (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id        bigint NOT NULL REFERENCES sip.linie(id),
    status          text NOT NULL CHECK (status IN ('draft', 'published', 'archived')),
    okres           daterange NOT NULL CHECK (NOT isempty(okres)),
    opublikowano_o  timestamptz,
    EXCLUDE USING gist (linia_id WITH =, okres WITH &&) WHERE (status = 'published')
);
```

Warunek czyta się tak: *„odrzuć zapis (kod SQLSTATE `23P01`), jeśli wśród opublikowanych wersji (`status = 'published'`) znajdą się dwa wiersze mające tę samą linię (`linia_id WITH =`) i jednocześnie nakładające się okresy (`okres WITH &&`)”*. Jednocześnie szkic roboczy (`status = 'draft'`) na nakładający się termin można przygotować z wyprzedzeniem.

## 2. Kalendarz komunikacyjny GTFS (`sip.kalendarze` + `sip.wyjatki_kalendarza`)

**GTFS** (*General Transit Feed Specification*) to powszechnie używany format wymiany rozkładów: zestaw plików tekstowych, z których korzystają m.in. mapy i planery podróży. Jego model kalendarza warto znać, bo rozwiązuje problem, który ma każda firma przewozowa. W komunikacji miejskiej sam zakres dat nie wystarczy — autobusy jeżdżą inaczej w dni robocze, inaczej w soboty, a w **Boże Narodzenie przypadające w piątek (`2026-12-25`)** jeżdżą według rozkładu **niedzielnego**. Model GTFS rozwiązuje to dwiema tabelami z naszego schematu `sip`:

- **`sip.kalendarze`** — wzorzec tygodniowy (`dni_tygodnia boolean[7]`, od poniedziałku do niedzieli) oraz zakres obowiązywania `okres daterange`,
- **`sip.wyjatki_kalendarza`** — nadpisania dla konkretnej daty: `typ = 1` (**dodaj** ten kalendarz w tym dniu), `typ = 2` (**odwołaj** ten kalendarz w tym dniu).

Pytanie „które kalendarze obowiązują danego dnia” rozkłada się na dwie części. Kalendarz działa, gdy data mieści się w jego okresie, dzień tygodnia jest w tablicy zaznaczony i nie ma dla tej daty wyjątku odwołującego. Działa też wtedy, gdy wyjątek go dodaje, niezależnie od dwóch pierwszych warunków. Zapytanie zapisuje to dosłownie. `LEFT JOIN` dołącza wyjątek dla wybranej daty (jeśli istnieje), `coalesce(w.typ, 0)` zamienia brak wyjątku na `0`, a `extract(isodow FROM ...)` daje numer dnia tygodnia, którym sięga się do tablicy:

```sql
-- Dane załadowane w sql/01-sip-pelny-schemat.sql:
-- id=1: 'Dni robocze'        ARRAY[true,true,true,true,true,false,false]
-- id=2: 'Soboty'             ARRAY[false,false,false,false,false,true,false]
-- id=3: 'Niedziele i święta' ARRAY[false,false,false,false,false,false,true]
-- Wyjątek na piątek 2026-12-25: (1, '2026-12-25', 2) [odwołaj robocze], (3, '2026-12-25', 1) [dodaj świąteczne]

SELECT k.id, k.nazwa
FROM sip.kalendarze k
LEFT JOIN sip.wyjatki_kalendarza w
       ON w.kalendarz_id = k.id AND w.data = DATE '2026-12-25'
WHERE (k.okres @> DATE '2026-12-25'
       AND k.dni_tygodnia[extract(isodow FROM DATE '2026-12-25')::int]
       AND coalesce(w.typ, 0) <> 2)
   OR w.typ = 1;
```

Wynik z PostgreSQL 17:

```text
 id |       nazwa
----+--------------------
  3 | Niedziele i święta
(1 row)
```

`typ = 1` włącza kalendarz także poza jego `okres`, tak jak w GTFS, gdzie `calendar_dates` działa niezależnie od zakresu dat z `calendar`. Jeśli chcesz inaczej, dodaj do tej gałęzi warunek na `okres`.

> **Pułapka (indeksowanie tablic w SQL od `1`):** w PostgreSQL tablice są domyślnie indeksowane **od `1`**, a nie od `0` jak w Go. Dlatego `extract(isodow FROM data)::int` (zwracające `1` dla poniedziałku, `5` dla piątku i `7` dla niedzieli) pasuje do `dni_tygodnia[1..7]` bez przesunięcia. Zwykłe `dow` zwraca dla niedzieli `0`, a odczyt elementu spoza tablicy daje w PostgreSQL `NULL` zamiast błędu, więc niedzielne kursy zniknęłyby bez ostrzeżenia.

## Ćwiczenia

1. **Drugi dzień świąt (sobota):** dopisz wiersze do `sip.wyjatki_kalendarza` dla **`2026-12-26` (sobota)** tak, aby zamiast rozkładu sobotniego obowiązywał rozkład `Niedziele i święta`. Co trzeba było odwołać, a co dodać?
2. **Zakres „do odwołania”:** jak w typie `daterange` zapiszesz cennik biletów obowiązujący od `2026-09-01` **bez znanej daty końcowej** (nieskończoność w przyszłość) i co zwróci dla niego warunek `okres @> DATE '2035-05-01'`?

<details><summary>Rozwiązania referencyjne</summary>

1. Ponieważ `2026-12-26` to sobota (`isodow = 6`), normalnie włączyłby się kalendarz `id = 2` (`Soboty`). Trzeba więc odwołać `Soboty` (`typ = 2`) i dodać `Niedziele i święta` (`typ = 1`):
   ```sql
   INSERT INTO sip.wyjatki_kalendarza (kalendarz_id, data, typ) VALUES
       (2, '2026-12-26', 2),
       (3, '2026-12-26', 1);
   ```
2. Pusta prawa granica w nawiasie otwartym oznacza brak końca: `'[2026-09-01,)'::daterange`. Zapis `'[2026-09-01,infinity)'` zachowa się tu podobnie, ale to inna wartość: porównanie obu zakresów daje `false`, a `upper_inf` zwraca dla niego `false`, bo koniec jest podany. Wybierz jedną postać i trzymaj się jej. Operator `@>` dla `'2035-05-01'` zwróci `true`, a `EXCLUDE USING gist` nadal wykryje kolizję z każdym innym cennikiem po `2026-09-01`.

</details>

## Ściągawka

| Konstrukcja PostgreSQL | Znaczenie |
|---|---|
| `'[2026-09-01, 2027-01-01)'::daterange` | Przedział półotwarty `[od, do)` (zalecany standard bez luk na stykach) |
| `'[2026-09-01,)'::daterange` | Okres otwarty od daty początkowej „do odwołania” |
| `okres @> DATE '2026-12-25'` | Sprawdzenie, czy punkt w czasie leży w zakresie (wspierane przez `GiST`) |
| `okres_a && okres_b` | Sprawdzenie, czy dwa zakresy się nakładają |
| `EXCLUDE USING gist (id WITH =, okres WITH &&)` | Brak nakładających się okresów dla tej samej encji (`btree_gist`) |
| `extract(isodow FROM data)::int` | Dzień tygodnia ISO `1` (pon.) .. `7` (niedz.) — pasuje do tablic `1..7` |

## Podsumowanie

1. Modeluj przedziały czasowe pojedynczą kolumną `daterange` lub `tstzrange` w konwencji `[od, do)` zamiast dwóch osobnych kolumn `od`/`do`.
2. Używaj `EXCLUDE USING gist` z rozszerzeniem `btree_gist`, aby baza nie pozwoliła zapisać dwóch kolidujących w czasie rozkładów, rezerwacji lub cenników.
3. Para tabel `kalendarze` + `wyjatki_kalendarza` oddziela stały wzorzec tygodnia od świąt i dni specjalnych.

<!-- nawigacja -->

---

**Poprzedni moduł:** [7. Antywzorce projektowe w relacyjnych bazach danych](07-antywzorce.md) · **Następny moduł:** [9. Wersjonowanie rozkładów, dane historyczne i audyt](09-wersjonowanie-audyt.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
