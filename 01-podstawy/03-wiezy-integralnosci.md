---
id: "3"
title: "Więzy integralności (Constraints)"
difficulty: "intermediate"
section: "01-podstawy"
---

# 3. Więzy integralności (Constraints)

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [2. Typy danych w PostgreSQL — świadomy wybór](02-typy-danych.md)
- **Cele nauki:**
  1. Zrozumieć, dlaczego sama walidacja w aplikacji (Go/Angular) nie gwarantuje spójności danych.
  2. Stosować `PRIMARY KEY`, `NOT NULL`, `CHECK`, `FOREIGN KEY` (`ON DELETE`) oraz **`UNIQUE NULLS NOT DISTINCT`**.
  3. Używać **`EXCLUDE USING gist`**, żeby baza sama blokowała nakładające się okresy rozkładów jazdy.

---

Reguły dotyczące danych zapisuje się zwykle najpierw w kodzie: formularz nie przyjmie pustej nazwy, a serwis sprawdza, czy linia istnieje, zanim doda kurs. Działa to do pierwszego zapisu, który ten kod ominie. Skrypt importu, poprawka wpisana ręcznie w `psql`, druga aplikacja korzystająca z tej samej bazy albo dwa żądania obsługiwane w tej samej chwili potrafią zapisać coś, czego reguły „nie dopuszczają”. Błędne wiersze wychodzą na jaw po tygodniach, w raporcie albo w wyjątku daleko od miejsca zapisu, i trudno wtedy ustalić, skąd się wzięły.

Baza widzi każdy zapis, więc to w niej warto trzymać reguły, które muszą być prawdziwe zawsze. Zobaczysz najpierw cztery podstawowe więzy, potem dwie sytuacje, w których proste `UNIQUE` nie wystarcza (wartości `NULL` i nakładające się okresy), a na końcu decyzję, która przy usuwaniu danych potrafi kosztować najwięcej: co ma się stać z wierszami wskazującymi na usuwany rekord.

## 1. Jak to działa: baza jako ostatnia linia obrony

Dwóch dyspozytorów w tym samym momencie zapisuje nowy rozkład dla linii `175` na listopad–grudzień. W obu żądaniach aplikacja zrobi `SELECT` („czy jest konflikt?”), oba zobaczą „brak konfliktu” i oba zrobią `INSERT`. W bazie są dwa sprzeczne rozkłady, choć walidacja w aplikacji nie zawierała błędu. Taki błąd nazywa się **wyścigiem** (*race condition*): wynik zależy od tego, które żądanie zdąży pierwsze. W testach z jednym użytkownikiem nie wystąpi nigdy.

**Więzy integralności (*constraints*)** sprawdza sama baza przy zapisie, z uwzględnieniem innych trwających transakcji. Działają więc także przy równoległych żądaniach, w skryptach importu i przy ręcznych poprawkach. Walidacja w aplikacji nadal jest potrzebna, bo daje czytelny komunikat; naruszenie więzu trzeba dodatkowo przechwycić po kodzie błędu (`23505` dla `UNIQUE`, `23503` dla klucza obcego, `23514` dla `CHECK`, `23P01` dla `EXCLUDE`). Te pięcioznakowe kody (`SQLSTATE`) są częścią standardu i nie zależą od języka komunikatów serwera, więc to je, a nie treść błędu, sprawdza się w kodzie.

### Podstawowe więzy

Zacznijmy od czterech, które spotkasz w niemal każdej tabeli. Widać je wszystkie w pliku z danymi startowymi:

- **`NOT NULL`** — kolumna musi mieć wartość. Domyślnie każda kolumna dopuszcza `NULL`, więc o obowiązkowości trzeba powiedzieć jawnie.
- **`UNIQUE`** — wartość (lub zestaw wartości) nie może się powtórzyć, np. `kod` przystanku. Baza zakłada do tego indeks i dzięki niemu wykrywa duplikat nawet wtedy, gdy dwie transakcje wstawiają go jednocześnie.
- **`PRIMARY KEY`** — główny identyfikator wiersza: `UNIQUE` i `NOT NULL` razem, najwyżej jeden na tabelę. Może obejmować kilka kolumn, jak `(wariant_id, kolejnosc)` w `wariant_przystanki`: ten sam numer kolejny wolno użyć w różnych wariantach, ale nie dwa razy w jednym.
- **`CHECK (warunek)`** — dowolny warunek na wartościach **jednego wiersza**, np. `CHECK (czas_min >= 0)`. Nie może zaglądać do innych wierszy ani tabel; do takich reguł służą `UNIQUE`, klucz obcy i `EXCLUDE`.

> **Pułapka:** `CHECK` odrzuca wiersz tylko wtedy, gdy warunek jest **fałszywy**. Dla `NULL` porównanie `cena > 0` daje wynik nieznany, więc `CHECK (cena > 0)` przepuści wiersz bez ceny. Jeśli wartość jest wymagana, dodaj też `NOT NULL`.

## 2. `UNIQUE NULLS NOT DISTINCT` (PostgreSQL 15+)

Wyobraź sobie tabelę ustawień: `klucz` to nazwa ustawienia, a `wariant` mówi, kogo ono dotyczy, przy czym `NULL` oznacza „wartość domyślna dla wszystkich”. Dla jednego klucza powinna istnieć najwyżej jedna wartość domyślna. Tymczasem domyślnie w SQL wartość `NULL` jest „nieznana”, więc dwa wiersze `('motyw', NULL)` i `('motyw', NULL)` w zwykłym `UNIQUE` **nie** są traktowane jako duplikaty. Gdy chcesz pozwolić na **najwyżej jeden** domyślny wiersz z `NULL`, dopisz `NULLS NOT DISTINCT`:

```sql
CREATE TABLE sip.ustawienia_demo (
    id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    klucz    text NOT NULL,
    wariant  text,
    wartosc  text NOT NULL,
    UNIQUE NULLS NOT DISTINCT (klucz, wariant)
);

INSERT INTO sip.ustawienia_demo (klucz, wariant, wartosc) VALUES ('motyw', NULL, 'jasny');
INSERT INTO sip.ustawienia_demo (klucz, wariant, wartosc) VALUES ('motyw', NULL, 'ciemny');
```

Wynik z PostgreSQL 17:

```text
INSERT 0 1
ERROR:  duplicate key value violates unique constraint "ustawienia_demo_klucz_wariant_key"
DETAIL:  Key (klucz, wariant)=(motyw, null) already exists.
```

## 3. `EXCLUDE USING gist` — zero nakładających się rozkładów

`UNIQUE` potrafi powiedzieć tylko „nie może być dwóch **takich samych** wartości”. Okresy `1 września – 31 grudnia` i `1 listopada – 31 stycznia` nie są takie same, a mimo to się kłócą. Potrzebna jest ogólniejsza reguła: „nie może być dwóch wierszy, które ze sobą kolidują”, gdzie to ty określasz, co znaczy „kolidują”.

Regułę „okresy tej samej linii nie mogą się nakładać” da się więc zapisać w definicji tabeli. Typ **`daterange`** zapisuje przedział półotwarty `[od, do)` (czyli *od* włącznie, *do* wyłącznie — dlatego koniec jednego okresu może być początkiem następnego, a żaden dzień nie należy do obu). Operator **`&&`** oznacza „zakresy się nakładają”. Więz `EXCLUDE` odrzuca wiersz, jeśli w tabeli jest już inny, dla którego wszystkie podane porównania są prawdziwe: ta sama linia (`=`) i nakładający się okres (`&&`). Więz sprawdzany jest przez indeks typu **GiST**, który w odróżnieniu od zwykłego indeksu B-Tree (uporządkowanego drzewa do równości i porównań) potrafi odpowiadać na pytania w rodzaju „które zakresy nachodzą na ten”. **Rozszerzenie** to dodatek do serwera włączany w konkretnej bazie przez `CREATE EXTENSION`; `btree_gist` jest potrzebne, żeby indeks GiST obsłużył także zwykłą równość `bigint`:

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TABLE sip.obowiazywanie_rozkladu (
    id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id bigint NOT NULL,
    okres    daterange NOT NULL,
    EXCLUDE USING gist (linia_id WITH =, okres WITH &&)
);

INSERT INTO sip.obowiazywanie_rozkladu (linia_id, okres) VALUES (1, '[2026-09-01,2026-12-31)');
INSERT INTO sip.obowiazywanie_rozkladu (linia_id, okres) VALUES (1, '[2026-11-01,2027-01-31)'); -- błąd!
INSERT INTO sip.obowiazywanie_rozkladu (linia_id, okres) VALUES (1, '[2026-12-31,2027-03-01)'); -- OK!
```

Wynik z PostgreSQL 17:

```text
INSERT 0 1
ERROR:  conflicting key value violates exclusion constraint "obowiazywanie_rozkladu_linia_id_okres_excl"
DETAIL:  Key (linia_id, okres)=(1, [2026-11-01,2027-01-31)) conflicts with existing key (linia_id, okres)=(1, [2026-09-01,2026-12-31)).
INSERT 0 1
```

W wyniku widać wszystkie trzy przypadki: pierwszy okres się zapisał, drugi (od listopada) baza odrzuciła i podała, z czym koliduje, a trzeci, zaczynający się dokładnie 31 grudnia, przeszedł.

Więz tworzy indeks GiST, który zajmuje miejsce i spowalnia zapisy bardziej niż indeks B-Tree. Dla rozkładów, zmienianych rzadko, to niewielki koszt; dla tabeli przyjmującej tysiące wierszy na sekundę trzeba go zmierzyć.

## 4. `FOREIGN KEY` i bezpieczne `ON DELETE`

Klucz obcy gwarantuje, że wskazywany wiersz istnieje. Trzeba więc zdecydować, co ma się stać, gdy ktoś próbuje ten wskazywany wiersz (**rodzica**) usunąć, a inne (**dzieci**) nadal się do niego odwołują. Decyzję zapisuje się przy kluczu, np. `REFERENCES linie(id) ON DELETE CASCADE`:

- **`RESTRICT` / `NO ACTION`:** nie pozwolą usunąć przystanku, jeśli używa go jakiś wariant trasy. Domyślne jest `NO ACTION`; różni się od `RESTRICT` tym, że sprawdzenie następuje po wykonaniu instrukcji i można je odłożyć do końca transakcji (`DEFERRABLE`).
- **`CASCADE`:** pasuje do wierszy, które nie istnieją bez rodzica (usunięcie wariantu trasy usuwa jego `wariant_przystanki`). Jest **niebezpieczne** dla danych historycznych i biletów, bo jeden `DELETE` usuwa je bez ostrzeżenia.
- **`SET NULL`:** gdy powiązanie jest opcjonalne (np. autor komunikatu usunięty, ale sam komunikat zostaje).

PostgreSQL sam zakłada indeks dla `PRIMARY KEY` i `UNIQUE`, ale **nie zakłada go na kolumnie z kluczem obcym**. Bez niego usunięcie jednej linii wymaga przejrzenia całej tabeli, która się do niej odwołuje, żeby sprawdzić, czy nikt tej linii nie używa. Dlatego taki indeks zwykle dodaje się ręcznie, np. `CREATE INDEX ON sip.wykonane_kursy (linia_id);`. Ten sam indeks przyspieszy też złączenia po tej kolumnie.

## Ćwiczenia

1. Jaką akcję `ON DELETE` ustawisz dla: (a) `wariant_przystanki.wariant_id`, (b) `wykonane_kursy.linia_id`, (c) `komunikaty.autor_id` (hipotetyczna kolumna wskazująca autora komunikatu)?
2. Dlaczego w przykładzie `obowiazywanie_rozkladu` przedział `[2026-12-31,2027-03-01)` został zaakceptowany mimo istniejącego `[2026-09-01,2026-12-31)`?

<details><summary>Odpowiedź</summary>

1. (a) `ON DELETE CASCADE` (kolejność przystanków nie ma sensu bez wariantu), (b) `RESTRICT` (nie wolno skasować linii mającej historię kursów), (c) `SET NULL` (komunikat może przetrwać usunięcie konta autora).
2. Ponieważ nawias `)` oznacza przedział półotwarty (nie zawiera `2026-12-31`), a `[` zawiera `2026-12-31` — więc oba przedziały stykają się bez żadnego wspólnego dnia (`&&` zwraca `false`).

</details>

## Ściągawka

| Więz | Gwarancja |
|---|---|
| `NOT NULL` | Kolumna zawsze ma wartość |
| `UNIQUE NULLS NOT DISTINCT` | Brak duplikatów, przy czym dwa `NULL` też są duplikatem |
| `CHECK (...)` | Reguła logiczna w obrębie jednego wiersza |
| `FOREIGN KEY ... ON DELETE RESTRICT` | Zakaz usuwania rodzica z istniejącymi dziećmi |
| `EXCLUDE USING gist` | Zakaz nakładających się zakresów (`daterange`, `tstzrange`) |

## Podsumowanie

1. Więzy działają także przy równoległych zapisach. Walidacja w aplikacji daje czytelny komunikat, ale sama nie gwarantuje spójności.
2. `daterange` półotwarty `[od, do)` z `EXCLUDE USING gist` nie pozwala zapisać nakładających się rozkładów.

<!-- nawigacja -->

---

**Poprzedni moduł:** [2. Typy danych w PostgreSQL — świadomy wybór](02-typy-danych.md) · **Następny moduł:** [4. SQL do sprawnego codziennego pisania: `JOIN`, `GROUP BY` i `NULL`](04-sql-codzienny.md) · [Spis treści](../README.md#część-1-fundamenty-i-sql)
