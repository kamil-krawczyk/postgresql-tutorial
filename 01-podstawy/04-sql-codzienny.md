---
id: "4"
title: "SQL do sprawnego codziennego pisania: JOIN, GROUP BY i NULL"
difficulty: "beginner"
section: "01-podstawy"
---

# 4. SQL do sprawnego codziennego pisania: `JOIN`, `GROUP BY` i `NULL`

## Informacje o module

- **Poziom trudności:** beginner
- **Wymagania wstępne:** [0. SQL od absolutnego zera](00-sql-od-zera.md) oraz [3. Więzy integralności](03-wiezy-integralnosci.md)
- **Cele nauki:**
  1. Rozumieć **logiczną kolejność** wykonywania zapytania (dlaczego alias z `SELECT` nie działa w `WHERE`).
  2. Łączyć wiele tabel przez **`INNER JOIN`** i **`LEFT JOIN`** (na danych z `sql/00-seed-sip.sql`).
  3. Grupować wiersze przez **`GROUP BY`**, filtrować grupy przez **`HAVING`** i liczyć warunkowo przez **`FILTER (WHERE ...)`**.
  4. Unikać typowych pułapek z `NULL` w złączeniach i agregacjach (`COALESCE`, `count(kolumna)`).

---

Dotąd każde zapytanie czytało jedną tabelę. Tymczasem pytania, które zadaje się w praktyce, prawie zawsze wymagają kilku naraz: „ile kursów wykonała każda linia i ile z nich się spóźniło?”. Numer linii jest w `linie`, kursy w `wykonane_kursy`, a odpowiedź ma jeden wiersz na linię, choć kursów jest więcej. Potrzebujesz więc dwóch narzędzi: **złączenia** (`JOIN`), które skleja wiersze z różnych tabel, i **grupowania** (`GROUP BY`), które wiele wierszy zwija w jeden. Zanim do nich przejdziemy, warto wiedzieć, w jakiej kolejności baza rozpatruje części zapytania, bo z tego wynika większość niespodzianek.

Takie zapytania pisze się codziennie i równie łatwo mylą się po cichu. Linia bez ani jednego kursu znika z raportu, choć właśnie ona powinna w nim być. Licznik pokazuje `1` tam, gdzie nie ma żadnego kursu. Średnie opóźnienie liczy się tylko z tych wierszy, w których pomiar w ogóle jest. Baza w żadnym z tych przypadków nie zgłasza błędu, bo zapytanie jest poprawne, tylko odpowiada na inne pytanie niż to, które miało paść. Każdą z tych pułapek zobaczysz na małych danych, na których wynik da się sprawdzić ręcznie.

## 1. Jak to działa: logiczna kolejność wykonywania

`SELECT` stoi na początku zapytania, ale baza **nie** wykonuje go jako pierwszego. Kolejność logiczna, która określa wynik, jest taka:

1. **`FROM` i `JOIN`** — zbierz tabele i połącz pasujące wiersze.
2. **`WHERE`** — odrzuć pojedyncze wiersze niepasujące do warunku.
3. **`GROUP BY`** — zwiń pasujące wiersze w grupy.
4. **`HAVING`** — odrzuć całe grupy niepasujące do warunku.
5. **`SELECT`** — wylicz wynikowe kolumny i nadaj im aliasy (`AS ...`).
6. **`ORDER BY`** — posortuj wynik.
7. **`LIMIT` / `OFFSET`** — ogranicz liczbę wierszy.

**Alias** to nazwa nadana przez `AS`, np. `opoznienie_sec / 60 AS minuty`. Nie można go użyć w `WHERE`: w kroku 2 alias z kroku 5 jeszcze nie istnieje, więc `WHERE minuty > 1` kończy się błędem `column "minuty" does not exist`. Trzeba powtórzyć wyrażenie: `WHERE opoznienie_sec / 60 > 1`. W `ORDER BY` (krok 6) alias już działa. Fizycznie baza może wykonać te kroki w innej kolejności (np. filtrować jeszcze przed złączeniem), o ile wynik się nie zmieni.

## 2. Łączenie tabel: `INNER JOIN` vs `LEFT JOIN`

W bazie relacyjnej tabela `wykonane_kursy` trzyma tylko liczbę `linia_id` (np. `1`), a numer `'175'` i typ `'autobus'` są w tabeli `linie`. Żeby zobaczyć oba razem, łączysz tabele po kluczu **`ON k.linia_id = l.id`**.

Złączenie możesz sobie wyobrazić tak: baza bierze każdy wiersz pierwszej tabeli, szuka w drugiej wszystkich wierszy spełniających warunek `ON` i dla każdej takiej pary tworzy jeden wiersz wyniku. Linia z trzema kursami pojawi się więc trzy razy. `AS k` i `AS l` to krótkie nazwy tabel, dzięki którym nie trzeba przy każdej kolumnie pisać pełnej nazwy. Przedrostek (`k.`, `l.`) jest konieczny, gdy kolumna o tej nazwie istnieje w obu tabelach, jak `id`.

### `INNER JOIN` — tylko pasujące wiersze
Linia trafia do wyniku **tylko wtedy**, gdy ma choć jeden wykonany kurs. `N32` nie ma żadnego, więc jej tu nie będzie:

```sql
SELECT l.numer, l.typ, k.pojazd_nr, k.opoznienie_sec
FROM sip.wykonane_kursy AS k
INNER JOIN sip.linie AS l ON l.id = k.linia_id
ORDER BY l.numer, k.odjazd_o;
```

| numer | typ | pojazd_nr | opoznienie_sec |
| :---: | :---: | :---: | :---: |
| `175` | `autobus` | `BUS-101` | `0` |
| `175` | `autobus` | `BUS-102` | `240` |
| `175` | `autobus` | `BUS-101` | `60` |
| `504` | `autobus` | `BUS-205` | `420` |
| `9` | `tramwaj` | `TRM-009` | `-30` |
| `9` | `tramwaj` | `TRM-009` | *`NULL`* |

Linia `9` jest na końcu, bo `numer` to tekst, a teksty porównuje się znak po znaku.

Samo `JOIN` bez dodatków znaczy `INNER JOIN`.

### `LEFT JOIN` — zachowaj wszystkie wiersze z lewej tabeli
Chcesz zobaczyć **wszystkie linie**, nawet te, które dzisiaj nie wykonały ani jednego kursu (jak `N32`). `LEFT JOIN` zachowuje każdy wiersz z tabeli po lewej stronie słowa `JOIN` (tu `linie`), a gdy nie znajdzie dla niego pary, wypełnia kolumny prawej tabeli wartościami `NULL`:

```sql
SELECT l.numer, k.pojazd_nr, k.opoznienie_sec
FROM sip.linie AS l
LEFT JOIN sip.wykonane_kursy AS k ON k.linia_id = l.id
ORDER BY l.numer;
```

Linia `N32` pojawi się w wyniku z `pojazd_nr = NULL` i `opoznienie_sec = NULL`. Dopisanie `WHERE k.id IS NULL` odpowiada na pytanie **„które linie nie mają żadnego kursu?”**.

> **Pułapka:** jeśli w `LEFT JOIN` dodasz warunek na *prawą* tabelę w **`WHERE`** (np. `WHERE k.opoznienie_sec > 60`), **`LEFT JOIN` zadziała jak `INNER JOIN`**, bo wiersze z `NULL` nie spełniają `> 60`. Żeby zachować wszystkie wiersze z lewej tabeli, przenieś warunek do `ON ...`.

Różnicę widać, gdy uruchomisz oba warianty. `ON` decyduje, które wiersze tworzą parę (krok 1), a `WHERE` odrzuca gotowe wiersze już po złączeniu (krok 2). Pierwsze zapytanie zwraca tylko linie `175` i `504`:

```sql
SELECT l.numer, k.pojazd_nr, k.opoznienie_sec
FROM sip.linie AS l
LEFT JOIN sip.wykonane_kursy AS k ON k.linia_id = l.id
WHERE k.opoznienie_sec > 60
ORDER BY l.numer;
```

Drugie zwraca wszystkie cztery linie, przy czym `9` i `N32` mają `NULL` w kolumnach kursu, bo nie znalazł się dla nich kurs spóźniony o ponad minutę:

```sql
SELECT l.numer, k.pojazd_nr, k.opoznienie_sec
FROM sip.linie AS l
LEFT JOIN sip.wykonane_kursy AS k
       ON k.linia_id = l.id AND k.opoznienie_sec > 60
ORDER BY l.numer;
```

## 3. Grupowanie (`GROUP BY`), `HAVING` i `FILTER (WHERE ...)`

Żeby policzyć statystyki **dla każdej linii**, zwijasz jej wiersze w jeden wiersz wyniku. `GROUP BY` wskazuje, co wyznacza grupę, a **funkcje agregujące** liczą jedną wartość z całej grupy: `count` liczy wiersze, `avg` średnią, a `sum`, `min` i `max` sumę, najmniejszą i największą wartość.

W wyniku grupowania każda kolumna musi albo należeć do klucza grupy, albo być wynikiem agregatu. Inaczej baza nie wiedziałaby, którą z wielu wartości w grupie pokazać, i zgłosi błąd `column "..." must appear in the GROUP BY clause or be used in an aggregate function`. Grupujemy po `l.id`, bo to on jednoznacznie wyznacza linię, a `l.numer` dopisujemy, żeby można go było wyświetlić.

`FILTER (WHERE ...)` sprawia, że dany agregat bierze pod uwagę tylko część wierszy grupy. Dzięki temu w jednym zapytaniu policzysz i wszystkie kursy, i tylko spóźnione:

```sql
SELECT
    l.numer,
    count(k.id)                                        AS liczba_kursow,
    count(k.id) FILTER (WHERE k.opoznienie_sec > 180)  AS opoznione_powyzej_3min,
    round(avg(k.opoznienie_sec))                       AS sr_opoznienie_sec
FROM sip.linie AS l
LEFT JOIN sip.wykonane_kursy AS k ON k.linia_id = l.id
GROUP BY l.id, l.numer
ORDER BY l.numer;
```

| numer | liczba_kursow | opoznione_powyzej_3min | sr_opoznienie_sec |
| :---: | :---: | :---: | :---: |
| `175` | `3` | `1` | `100` |
| `504` | `1` | `1` | `420` |
| `9` | `2` | `0` | `-30` |
| `N32` | `0` | `0` | `NULL` |

Trzy szczegóły tego zapytania:
- **`count(k.id)` zamiast `count(*)` przy `LEFT JOIN`.** Dla linii `N32` istnieje 1 „pusty” wiersz z `k.id = NULL` — `count(*)` policzyłby go i pokazał `1`, a `count(k.id)` pomija `NULL` i pokazuje **`0`**.
- **`avg(k.opoznienie_sec)` pomija `NULL`** — dla linii `9` średnia to `-30` (tylko z jednego zmierzonego kursu).
- **Średnia dla `N32` to `NULL`**, bo ta linia nie ma żadnego kursu. Nie zamieniaj go odruchowo na zero przez `coalesce(..., 0)`: `0` znaczyłoby „średnio punktualnie”. Pokaż w interfejsie „brak danych”.

### `HAVING`: warunek na całą grupę

`WHERE` nie może odwołać się do `count(...)`, bo działa w kroku 2, zanim powstaną grupy. Warunek dotyczący grupy zapisuje się w `HAVING`, np. `HAVING count(k.id) >= 2` zostawi linie z co najmniej dwoma kursami (ćwiczenie 3). Warunek na pojedyncze wiersze zostaw w `WHERE`: baza odrzuci je wcześniej i będzie miała mniej do grupowania.

### `COALESCE`: wartość zastępcza dla `NULL`

`coalesce(a, b, ...)` zwraca pierwszy argument, który nie jest `NULL`. Przydaje się na etapie wyświetlania, gdy zamiast pustego pola chcesz pokazać czytelny opis:

```sql
SELECT kod, coalesce(dzielnica, 'poza podziałem') AS dzielnica
FROM sip.przystanki
ORDER BY kod;
```

Lotnisko Chopina dostanie w kolumnie `dzielnica` napis `poza podziałem`, a pozostałe przystanki swoje dzielnice. Dane w tabeli się nie zmieniają.

## Ćwiczenia

Korzystając z tabel z `sql/00-seed-sip.sql`:

1. Wypisz trasę wariantu `1` (linia `175 -> Lotnisko Chopina`) łącząc `wariant_przystanki` z `przystanki`: kolumny `kolejnosc`, `nazwa`, `czas_min`, posortowane po `kolejnosc`.
2. Znajdź wszystkie **przystanki**, które nie należą do żadnego wariantu trasy (`LEFT JOIN` + `WHERE ... IS NULL`).
3. Pokaż tylko te linie, które mają co najmniej `2` wykonane kursy (`HAVING count(k.id) >= 2`).

<details><summary>Rozwiązania referencyjne</summary>

1.
   ```sql
   SELECT vp.kolejnosc, p.nazwa, vp.czas_min
   FROM sip.wariant_przystanki AS vp
   INNER JOIN sip.przystanki AS p ON p.id = vp.przystanek_id
   WHERE vp.wariant_id = 1
   ORDER BY vp.kolejnosc;
   ```
   Wynik: `1 | Dworzec Centralny | 0`, `2 | Plac Narutowicza | 6`, `3 | Lotnisko Chopina | 22`.

2.
   ```sql
   SELECT p.kod, p.nazwa
   FROM sip.przystanki AS p
   LEFT JOIN sip.wariant_przystanki AS vp ON vp.przystanek_id = p.id
   WHERE vp.przystanek_id IS NULL
   ORDER BY p.kod;
   ```
   Wynik: `MOKOT-01`, `RONDO-01`, `ZAEJ-01`.

3.
   ```sql
   SELECT l.numer, count(k.id) AS liczba_kursow
   FROM sip.linie AS l
   INNER JOIN sip.wykonane_kursy AS k ON k.linia_id = l.id
   GROUP BY l.id, l.numer
   HAVING count(k.id) >= 2
   ORDER BY l.numer;
   ```
   Wynik: `175 | 3`, `9 | 2`.

</details>

## Ściągawka

| Konstrukcja | Kiedy użyć |
|---|---|
| `INNER JOIN` | Chcesz tylko wiersze, które mają parę w obu tabelach |
| `LEFT JOIN` | Chcesz *wszystkie* wiersze z lewej tabeli (nawet bez dopasowania) |
| `LEFT JOIN` + `WHERE prawa.id IS NULL` | Szukanie „brakujących” relacji (np. przystanki bez żadnej linii) |
| `GROUP BY` + `HAVING` | Agregacje i filtrowanie już po zgrupowaniu |
| `count(k.id)` vs `count(*)` | Przy `LEFT JOIN` używaj `count(k.id)`, żeby `NULL` liczył się jako `0` |
| `FILTER (WHERE ...)` | Czytelne zliczanie warunkowe bez `CASE WHEN` |
| `COALESCE(a, b)` | Pierwsza wartość niebędąca `NULL` |

## Podsumowanie

1. Logiczna kolejność to `FROM/JOIN → WHERE → GROUP BY → HAVING → SELECT → ORDER BY → LIMIT`.
2. Przy `LEFT JOIN` używaj `count(prawa.id)` (nie `count(*)`), a filtry na prawą tabelę umieszczaj w `ON`.
3. `FILTER (WHERE ...)` i `COALESCE` skracają zapytania raportowe, ale `COALESCE` może ukryć różnicę między zerem a brakiem danych.

<!-- nawigacja -->

---

**Poprzedni moduł:** [3. Więzy integralności (Constraints)](03-wiezy-integralnosci.md) · **Następny moduł:** [5. Modyfikacja danych i bezpieczne operacje](05-modyfikacja-danych.md) · [Spis treści](../README.md#część-1-fundamenty-i-sql)
