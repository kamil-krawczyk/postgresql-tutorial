---
id: "1"
title: "Podzapytania, CTE (WITH) i zapytania rekurencyjne"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "02-modelowanie/05-hierarchie-kolejnosc.md"
---

# 1. Podzapytania, CTE (`WITH`) i zapytania rekurencyjne

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** schemat `sip` z części 2 ([`02-modelowanie/sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql))
- **Cele nauki:**
  1. Unikać pułapki **`NOT IN` z `NULL`**, używając **`NOT EXISTS`**.
  2. Dzielić skomplikowane raporty na czytelne kroki za pomocą **CTE (`WITH`)** oraz rozumieć różnicę między `MATERIALIZED` a domyślnym wklejaniem (*inlining*) w PostgreSQL 12+.
  3. Przechodzić drzewa i grafy przesiadek przez **`WITH RECURSIVE`** z klauzulą **`CYCLE`**.

---

Długie zapytanie z zagnieżdżonymi podzapytaniami trudno czytać, więc kusi, żeby pobrać surowe wiersze i dokończyć pracę pętlami w Go. Wtedy jednak przez sieć idą dane, które baza mogła odfiltrować. **CTE** (*common table expression*, klauzula `WITH`) pozwala zapisać złożone zapytanie jako ciąg nazwanych kroków, z których każdy korzysta z poprzednich.

W module zobaczysz najpierw pułapkę, przez którą zapytanie o brak powiązania po cichu zwraca pusty wynik. Potem rozbijesz raport na kroki i sprawdzisz, co robi z nimi planer, a na końcu przejdziesz drzewo przystanków, którego głębokości nie znasz z góry.

Zacznijmy od pojęcia, na którym to wszystko stoi. **Podzapytanie** to `SELECT` w nawiasie, użyty wewnątrz innego zapytania. Może dać jedną wartość, listę wartości albo całą tabelę. Na przykład liczbę kursów każdej linii można policzyć tak, że dla każdego wiersza z `linie` wykonuje się osobne liczenie:

```sql
SELECT l.numer,
       (SELECT count(*) FROM sip.wykonane_kursy k WHERE k.linia_id = l.id) AS kursy
FROM sip.linie l
ORDER BY l.numer;
```

Wewnętrzne zapytanie odwołuje się do `l.id` z zewnętrznego, więc jest **skorelowane**: jego wynik zależy od bieżącego wiersza. Linia `N32` dostanie `0`. Ten zapis bywa czytelny dla jednej liczby, ale przy trzech takich kolumnach trzy razy opisujesz to samo przeszukiwanie, i wtedy lepiej pogrupować raz, a wynik dołączyć.

## 1. Groźna pułapka: dlaczego `NOT IN (SELECT ...)` zwraca zero wierszy?

`IN` sprawdza, czy wartość jest na liście zwróconej przez podzapytanie, a `NOT IN`, że jej tam nie ma. Kłopot pojawia się, gdy na liście znajdzie się `NULL`, czyli wartość nieznana. Skoro nie wiadomo, czym ona jest, baza nie może stwierdzić, że szukana wartość **na pewno** nie jest jej równa.

Załóżmy, że chcesz znaleźć w `sip.przystanki` wszystkie przystanki będące „liśćmi” drzewa (czyli takie, których `id` nie występuje w kolumnie `parent_id` żadnego innego przystanku). Wersja z `NOT IN` nie zwraca nic:

```sql
-- PUŁAPKA: w sip.przystanki główne przystanki mają parent_id = NULL!
SELECT count(*) FROM sip.przystanki
WHERE id NOT IN (SELECT parent_id FROM sip.przystanki);
-- Wynik: 0 wierszy!!
```

Dlaczego wynik to **`0`**, skoro 7 z 9 przystanków w naszej bazie nie ma żadnych dzieci?
Ponieważ `id NOT IN (NULL, 1, 7)` rozwija się w logice trójwartościowej SQL do:
`id <> NULL AND id <> 1 AND id <> 7` → `UNKNOWN AND true AND true` → **`UNKNOWN`**, które `WHERE` odrzuca tak samo jak fałsz. Dla `id` równego `1` lub `7` wynik jest fałszywy, dla pozostałych nieznany, więc nie przechodzi **żaden** wiersz.

Do sprawdzania braku powiązania używaj **`NOT EXISTS`**:

```sql
SELECT p.id, p.kod, p.nazwa
FROM sip.przystanki p
WHERE NOT EXISTS (
    SELECT 1 FROM sip.przystanki dziecko
    WHERE dziecko.parent_id = p.id
)
ORDER BY p.id;
```

`NOT EXISTS` pyta tylko, czy pasujący wiersz istnieje, więc `NULL` w `parent_id` niczego nie psuje. Dla każdego przystanku `p` baza sprawdza, czy jest choć jeden wiersz wskazujący na niego jako na rodzica. `SELECT 1` nie ma znaczenia: liczy się tylko, czy wiersz się znalazł, a przeszukiwanie może się skończyć na pierwszym. Planer potrafi też wykonać je jako *anti-join*, czyli złączenie zwracające wiersze bez pary. Dla `NOT IN` z podzapytaniem w PostgreSQL 17 tego nie robi: w najlepszym razie buduje tablicę haszującą, a gdy nie mieści się ona w `work_mem`, przegląda wynik podzapytania dla każdego wiersza. (PostgreSQL 19 potrafi zamienić `NOT IN` w *anti-join*, ale tylko wtedy, gdy wie, że po żadnej stronie nie wystąpi `NULL`).

## 2. CTE (`WITH`) i optymalizacja w PostgreSQL 17

Zwykłe CTE rozbija duże zapytanie na nazwane kroki. Czytasz je od góry: najpierw powstaje `statystyki_linii` (jeden wiersz na linię), potem główne zapytanie łączy ten wynik z tabelą `linie`, jakby był tabelą. Nazwa istnieje tylko na czas tego jednego zapytania. Od PostgreSQL 12 planer domyślnie **wkleja (*inlines*) nierekurencyjne CTE użyte raz** do głównego zapytania, dzięki czemu warunek z zewnątrz może skorzystać z indeksu wewnątrz CTE (*predicate pushdown*). W przykładzie warunek na `linia_id` dałoby się przenieść przed agregację, bo to kolumna z `GROUP BY`; warunku na `liczba_kursow` już nie:

```sql
WITH statystyki_linii AS (
    SELECT
        linia_id,
        count(*) AS liczba_kursow,
        round(avg(opoznienie_sec)) AS sr_opoznienie_sec
    FROM sip.wykonane_kursy
    GROUP BY linia_id
)
SELECT l.numer, l.typ, s.liczba_kursow, s.sr_opoznienie_sec
FROM sip.linie l
JOIN statystyki_linii s ON s.linia_id = l.id
WHERE l.aktywna = true
ORDER BY s.sr_opoznienie_sec DESC NULLS LAST;
```

> **W produkcji (`WITH nazwa AS MATERIALIZED (...)`):** CTE użyte kilka razy PostgreSQL domyślnie oblicza raz i zapamiętuje (w pamięci, a powyżej `work_mem` na dysku). Tak samo traktuje CTE z funkcją `VOLATILE`, np. `random()`. `AS MATERIALIZED` wymusza to zachowanie, np. żeby kosztowna funkcja PostGIS nie liczyła się wielokrotnie, a `AS NOT MATERIALIZED` pozwala wkleić CTE mimo kilku użyć. Zapamiętany wynik nie ma indeksów.

## 3. `WITH RECURSIVE` + `CYCLE` na drzewie `sip.przystanki`

Drzewo ma nieznaną z góry głębokość, więc żadna stała liczba złączeń nie wystarczy. `WITH RECURSIVE` pozwala zapytaniu korzystać z własnego wyniku i powtarzać krok, aż dojdzie do liści. Każde zapytanie rekurencyjne składa się z **kotwicy** (punktu startowego) oraz **kroku rekurencyjnego** połączonych przez `UNION ALL`. Kotwica wykonuje się raz, a krok rekurencyjny powtarza się na wierszach dodanych w poprzednim obiegu, aż nie doda żadnego. Klauzula **`CYCLE`** (od PostgreSQL 14) zapisuje w tablicy ścieżkę od korzenia: przerywa gałąź, w której `id` się powtórzyło, a sama ścieżka nadaje się do sortowania w głąb (*DFS*). Zapytanie rozwija cały węzeł `Dworzec Centralny` (`id = 1`):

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

## Ćwiczenia

1. **Kierunek w górę drzewa (od słupka do głównego dworca):** słupek `Dworzec Centralny 01` ma `id = 8`. Napisz zapytanie `WITH RECURSIVE`, które idzie **w górę** po `parent_id` aż do korzenia (`parent_id IS NULL`), wypisując ścieżkę przodków tego słupka.
2. **Data-modifying CTE:** jak w **jednym** zapytaniu SQL usunąć nieaktywne komunikaty (`aktywny = false`) z `sip.komunikaty` i jednocześnie zapisać usunięte wiersze do tabeli archiwalnej lub zwrócić ich liczbę na linię?

<details><summary>Rozwiązania referencyjne</summary>

1. W kotwicy startujemy od `WHERE id = 8`, a w kroku rekurencyjnym odwracamy warunek złączenia na `JOIN w_gore g ON rodzic.id = g.parent_id`:
   ```sql
   WITH RECURSIVE w_gore AS (
       SELECT id, parent_id, nazwa, 0 AS krok
       FROM sip.przystanki
       WHERE id = 8
       UNION ALL
       SELECT rodzic.id, rodzic.parent_id, rodzic.nazwa, g.krok + 1
       FROM sip.przystanki rodzic
       JOIN w_gore g ON rodzic.id = g.parent_id
   )
   SELECT id, krok, nazwa FROM w_gore ORDER BY krok;
   ```
2. PostgreSQL pozwala umieszczać `INSERT`/`UPDATE`/`DELETE ... RETURNING` wewnątrz CTE (**Data-Modifying CTE**):
   ```sql
   WITH usuniete AS (
       DELETE FROM sip.komunikaty
       WHERE aktywny = false
       RETURNING linia_id, id
   )
   SELECT linia_id, count(*) AS skasowano
   FROM usuniete
   GROUP BY linia_id;
   ```

   Do archiwizacji zamień `SELECT` na `INSERT INTO ... SELECT * FROM usuniete` (z `RETURNING *`). Wszystkie części takiego zapytania widzą ten sam stan danych sprzed jego rozpoczęcia, więc `SELECT` z `sip.komunikaty` w tym samym zapytaniu nadal pokazałby usuwane wiersze. Przy dużej liczbie rekordów usuwaj je partiami, żeby nie trzymać blokad przez cały czas operacji.

</details>

## Ściągawka

| Konstrukcja | Kiedy używać |
|---|---|
| `WHERE NOT EXISTS (SELECT 1 ...)` | Zamiast `NOT IN (SELECT ...)` (odporne na `NULL`, możliwy *anti-join*) |
| `WITH krok AS (...) SELECT ...` | Czytelna dekompozycja złożonych zapytań i agregacji wielopoziomowych |
| `WITH usuniete AS (DELETE ... RETURNING *)` | Atomowe przenoszenie/archiwizowanie lub podsumowywanie modyfikowanych wierszy |
| `WITH RECURSIVE ... CYCLE id SET ...` | Przechodzenie drzew (`parent_id`) i grafów z ochroną przed pętlą |

## Podsumowanie

1. Zamiast `NOT IN` z podzapytaniem używaj `NOT EXISTS`: pojedynczy `NULL` w podzapytaniu opróżnia cały wynik.
2. Rozbijaj wieloetapowe zapytania za pomocą CTE (`WITH`), zamiast pobierać surowe wiersze do aplikacji.
3. W zapytaniach `WITH RECURSIVE` dodawaj klauzulę `CYCLE` (oraz limit głębokości w grafach tras), aby cykl w danych nie zapętlił zapytania. Dodatkowym zabezpieczeniem jest `statement_timeout`.

<!-- nawigacja -->

---

**Poprzednia część:** [2. Projektowanie schematów i domena SIP](../02-modelowanie/11-postgis.md) · **Następny moduł:** [2. Funkcje oknowe (Window Functions)](02-window-functions.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
