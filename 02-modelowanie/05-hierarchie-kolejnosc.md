---
id: "5"
title: "Hierarchie, drzewa i kolejność elementów"
difficulty: "advanced"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/04-klucze-glowne.md"
---

# 5. Hierarchie, drzewa i kolejność elementów

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [4. Klucze główne: naturalne, syntetyczne i złożone](04-klucze-glowne.md)
- **Cele nauki:**
  1. Modelować drzewiastą strukturę węzła przesiadkowego (**zespół przystankowy / dworzec → peron → słupek przystankowy**) i porównać trzy podejścia: **Adjacency List** (`parent_id`), **`ltree`** oraz **Closure Table**.
  2. Zamieniać kolejność przystanków na trasie w jednej transakcji bez przejściowego błędu `duplicate key` dzięki **`DEFERRABLE`**.

---

Dla pasażera w wyszukiwarce „Dworzec Centralny” to jedno miejsce. Dla autobusu i tablicy LED to jednak konkretny fizyczny słupek `Dworzec Centralny 01` stojący na `Peronie 1` wewnątrz całego węzła `Dworzec Centralny` (tak jak `location_type` i `parent_station` w standardzie GTFS). W tym module modelujemy takie drzewo oraz listy, w których liczy się kolejność.

**Hierarchia** (drzewo) to dane, w których każdy element ma najwyżej jednego rodzica, a może mieć wiele dzieci: słupek leży na peronie, peron należy do dworca. Trudność polega na tym, że tabela jest płaska, a pytania dotyczą całych gałęzi („wszystkie słupki tego dworca”), których głębokości z góry nie znasz.

Obie rzeczy wyglądają na proste i obie uwierają z tego samego powodu: tabela to płaski zbiór wierszy, bez zagnieżdżeń i bez własnej kolejności. Pytanie o wszystkie słupki dworca wymaga wtedy tylu złączeń, ile poziomów ma drzewo, a zamiana dwóch przystanków miejscami potrafi skończyć się błędem duplikatu, choć stan końcowy jest poprawny. Porównasz trzy sposoby zapisu drzewa, przeczytasz całą gałąź jednym zapytaniem rekurencyjnym i nauczysz się odkładać sprawdzanie unikalności na koniec transakcji.

## 1. Jak modelować drzewo: Adjacency List vs `ltree` vs Closure Table

W naszym głównym schemacie [`sql/01-sip-pelny-schemat.sql`](sql/01-sip-pelny-schemat.sql) tabela `sip.przystanki` korzysta z wzorca **Adjacency List**: każdy wiersz ma klucz obcy wskazujący rodzica w tej samej tabeli. Nazwa *adjacency list* (lista sąsiedztwa) pochodzi z teorii grafów: przy każdym węźle zapisany jest tylko jego bezpośredni sąsiad w górę. Korzeń drzewa, czyli dworzec, ma `parent_id = NULL`. Definicja poniżej ma dodatkowo `CHECK`, którego w skrypcie nie ma, a który warto dodać we własnym schemacie.

```sql
CREATE TABLE sip.przystanki (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kod         text NOT NULL UNIQUE,
    nazwa       text NOT NULL,
    dzielnica   text,
    na_zadanie  boolean NOT NULL DEFAULT false,
    parent_id   bigint REFERENCES sip.przystanki(id),
    CHECK (parent_id IS DISTINCT FROM id) -- słupek nie może być własnym rodzicem!
);
CREATE INDEX idx_przystanki_parent ON sip.przystanki (parent_id);
```

`CHECK` blokuje tylko wskazanie na samego siebie. Dłuższy cykl (A → B → A) baza przyjmie, dlatego zapytanie rekurencyjne niżej ma zabezpieczenie `CYCLE`. Dwa pozostałe wzorce to `ltree` (rozszerzenie z typem przechowującym całą ścieżkę od korzenia) i **Closure Table** (osobna tabela z każdą parą przodek–potomek):

| Wzorzec | Zapis / przeniesienie gałęzi | Odczyt całego poddrzewa | Integralność `FOREIGN KEY` | Kiedy wybrać |
|---|---|---|---|---|
| **Adjacency List (`parent_id`)** | `UPDATE` 1 wiersza | `WITH RECURSIVE`: jedno złączenie na poziom drzewa | Pełna, natywna | **Domyślny wybór** (węzły przesiadkowe, działy, kategorie) |
| **`ltree` (`'waw.centr.p1.s01'`)** | Wymaga aktualizacji ścieżek potomków | Operator `<@` na indeksie `GiST`, bez rekurencji | Brak natywnego FK na fragmentach ścieżki | Drzewa rzadko zmieniane, za to często odczytywane całymi gałęziami |
| **Closure Table `(przod_id, potom_id, gleb)`** | Przebudowa par dla całej przenoszonej gałęzi | Zwykły `JOIN` bez rekurencji | Pełna na obu ID | Dziedziczone uprawnienia i częste pytania o przodków |

`WITH RECURSIVE` zaczyna od wiersza startowego i powtarza drugą część zapytania, dopóki zwraca ona nowe wiersze. `WITH nazwa AS (...)` definiuje pomocniczy, nazwany wynik, z którego można korzystać jak z tabeli (**CTE**, *common table expression*), a `RECURSIVE` pozwala mu odwoływać się do samego siebie. Część przed `UNION ALL` wybiera punkt startowy (`id = 1`), część po nim dokłada dzieci wierszy znalezionych w poprzednim kroku: najpierw perony, potem słupki, a gdy nic nowego nie ma, kończy. `glebokosc` liczy poziom, `repeat` robi z niego wcięcie, `CYCLE` zapamiętuje odwiedzone `id` w kolumnie `sciezka` i zatrzymuje się, gdy któreś się powtórzy. Pełne drzewo `Dworca Centralnego` (`id = 1`):

```sql
WITH RECURSIVE drzewo AS (
    SELECT id, parent_id, nazwa, 0 AS glebokosc
    FROM sip.przystanki
    WHERE id = 1
    UNION ALL
    SELECT p.id, p.parent_id, p.nazwa, d.glebokosc + 1
    FROM sip.przystanki p
    JOIN drzewo d ON p.parent_id = d.id
) CYCLE id SET czy_cykl USING sciezka
SELECT id, glebokosc, repeat('  ', glebokosc) || nazwa AS struktura
FROM drzewo
WHERE NOT czy_cykl
ORDER BY sciezka;
```

Wynik z PostgreSQL 17:

```text
 id | glebokosc |           struktura
----+-----------+-------------------------------
  1 |         0 | Dworzec Centralny
  7 |         1 |   Dworzec Centralny - Peron 1
  8 |         2 |     Dworzec Centralny 01
  9 |         2 |     Dworzec Centralny 02
(4 rows)
```

## 2. Zmiana kolejności przystanków na trasie i pułapka `UNIQUE` bez `DEFERRABLE`

W tabeli `sip.wariant_przystanki` pilnujemy porządku kluczem `PRIMARY KEY (wariant_id, kolejnosc)`. Dyspozytor w panelu zamienia miejscami przystanek nr `2` i nr `3` na wariancie `1`. Najprostszy sposób to jedna instrukcja `UPDATE` z wyrażeniem `CASE`, które wybiera nową pozycję zależnie od starej. Tu pojawia się kłopot:

> **Pułapka (`duplicate key` w połowie `UPDATE`):** w PostgreSQL zwykłe ograniczenie `PRIMARY KEY` / `UNIQUE` jest sprawdzane **przy każdym zapisywanym wierszu** w trakcie instrukcji `UPDATE`. Na zwykłym kluczu zapytanie `UPDATE ... SET kolejnosc = CASE kolejnosc WHEN 2 THEN 3 WHEN 3 THEN 2 END` kończy się błędem `duplicate key value violates unique constraint`, bo w chwili przepisywania wiersza `2 → 3` stary wiersz `3` jeszcze istnieje.

Rozwiązuje to klauzula **`DEFERRABLE`**. Klucz odraczalny w trybie `IMMEDIATE` jest sprawdzany na końcu instrukcji, a po `SET CONSTRAINTS ... DEFERRED` dopiero przy `COMMIT`. Tak zdefiniowany jest klucz w `01-sip-pelny-schemat.sql`:

```sql
-- W definicji tabeli:
-- PRIMARY KEY (wariant_id, kolejnosc) DEFERRABLE INITIALLY IMMEDIATE

-- Podczas edycji kolejności przez dyspozytora:
BEGIN;
SET CONSTRAINTS sip.wariant_przystanki_pkey DEFERRED;

UPDATE sip.wariant_przystanki
SET kolejnosc = CASE kolejnosc WHEN 2 THEN 3 WHEN 3 THEN 2 END
WHERE wariant_id = 1 AND kolejnosc IN (2, 3);

COMMIT; -- tutaj Postgres sprawdza unikalność po całej zamianie: 100% sukcesu!
```

Tę zamianę wykonuje jedna instrukcja, więc przeszłaby także bez `SET CONSTRAINTS`. Odroczenie do `COMMIT` jest potrzebne, gdy zmieniasz kolejność kilkoma instrukcjami, np. osobnym `UPDATE` dla każdego przystanku. `INITIALLY IMMEDIATE` sprawia, że poza takimi transakcjami błąd nadal wskazuje instrukcję, która go spowodowała, a nie `COMMIT`.

**Ograniczenia klucza odraczalnego.** Nie może być podstawą `ON CONFLICT`: upsert na `sip.wariant_przystanki` kończy się błędem `ON CONFLICT does not support deferrable unique constraints/exclusion constraints as arbiters`. Nie może też na niego wskazywać klucz obcy z innej tabeli. Jeśli potrzebujesz którejś z tych rzeczy, zostaw zwykły klucz i zmieniaj kolejność w dwóch krokach (najpierw przesunięcie na wolne numery, potem na docelowe) albo usuń i wstaw wszystkie pozycje wariantu w jednej transakcji.

## Ćwiczenia

1. **Zapomniany indeks na `parent_id`:** dlaczego w `01-sip-pelny-schemat.sql` tuż pod `CREATE TABLE sip.przystanki` utworzyliśmy ręcznie `CREATE INDEX idx_przystanki_parent ON sip.przystanki (parent_id)`? Co działoby się bez niego podczas każdego kroku `WITH RECURSIVE` oraz przy `DELETE` przystanku?
2. **Wstawianie przystanku w środek trasy:** na wariancie `1` masz przystanki o `kolejnosc` od `1` do `25` i chcesz wstawić nowy przystanek na pozycję `5`, przesuwając dotychczasowe `5..25` o `+1`. Napisz transakcję SQL, która to wykona.

<details><summary>Rozwiązania referencyjne</summary>

1. PostgreSQL sam tworzy indeks dla `PRIMARY KEY` i `UNIQUE` (oraz `EXCLUDE`), ale **nie** dla kolumny `FOREIGN KEY`. Bez `idx_przystanki_parent` każdy krok rekurencyjny `JOIN drzewo d ON p.parent_id = d.id` oraz każde sprawdzenie więzów przy usuwaniu wiersza czytałoby całą tabelę przystanków (`Seq Scan`).
2. Odraczamy klucz główny na czas transakcji, przesuwamy ogon o `+1` i wstawiamy nowy punkt:
   ```sql
   BEGIN;
   SET CONSTRAINTS sip.wariant_przystanki_pkey DEFERRED;
   UPDATE sip.wariant_przystanki
   SET kolejnosc = kolejnosc + 1
   WHERE wariant_id = 1 AND kolejnosc >= 5;

   INSERT INTO sip.wariant_przystanki (wariant_id, kolejnosc, przystanek_id, czas_min)
   VALUES (1, 5, 2, 4);
   COMMIT;
   ```

</details>

## Ściągawka

| Problem | Rozwiązanie w PostgreSQL |
|---|---|
| Drzewo węzła `dworzec → peron → słupek` | `parent_id bigint REFERENCES przystanki(id)` + **obowiązkowy indeks** na `parent_id` |
| Pobranie całego poddrzewa z ochroną przed pętlą | `WITH RECURSIVE ... CYCLE id SET czy_cykl USING sciezka` |
| Bezkonfliktowa zamiana / przesunięcie `kolejnosc` | `PRIMARY KEY (wariant_id, kolejnosc) DEFERRABLE INITIALLY IMMEDIATE` + `SET CONSTRAINTS ... DEFERRED` |

## Podsumowanie

1. Hierarchię zacznij od `parent_id` z indeksem B-Tree oraz `WITH RECURSIVE ... CYCLE` — daje pełną integralność `FOREIGN KEY`, a przeniesienie gałęzi zmienia jeden wiersz.
2. Załóż indeks na kolumnie `parent_id`, bo PostgreSQL nie zrobi tego sam.
3. Klucz porządkowy (`(wariant_id, kolejnosc)`) oznaczony jako `DEFERRABLE INITIALLY IMMEDIATE` pozwala zmieniać kolejność bez przejściowych kolizji, ale wyklucza `ON CONFLICT` i klucze obce wskazujące na ten klucz.

<!-- nawigacja -->

---

**Poprzedni moduł:** [4. Klucze główne: naturalne, syntetyczne i złożone](04-klucze-glowne.md) · **Następny moduł:** [6. Polimorfizm, EAV i `JSONB`](06-polimorfizm-eav-jsonb.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
