---
id: "5"
title: "Wyszukiwanie tekstowe i paginacja keyset"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/04-widoki-materializowane.md"
---

# 5. Wyszukiwanie tekstowe i paginacja `keyset`

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [4. Widoki, widoki zmaterializowane i kolumny generowane](04-widoki-materializowane.md)
- **Cele nauki:**
  1. Zbudować wyszukiwarkę przystanków odporną na **literówki i brak polskich znaków** za pomocą **`pg_trgm`** (+ indeks `GIN` / `GiST`) oraz **`unaccent`**, bez osobnego systemu wyszukiwania.
  2. Rozumieć różnicę między trójgramami (`pg_trgm`) a wyszukiwaniem pełnotekstowym (**FTS**: `tsvector` + `tsquery`).
  3. Zastąpić paginację `OFFSET` paginacją kursorową **`keyset` (`(utworzono_o, id) < ($1, $2)`)** której koszt nie zależy od numeru strony.

---

Pasażer wpisuje na telefonie `"Dwozec Centraly"` albo `"narutowicza"` bez wielkich liter i polskich znaków diakrytycznych. Zwykłe `WHERE nazwa = ...` niczego nie znajdzie, a `WHERE nazwa ILIKE '%central%'` bez odpowiedniego indeksu przeskanuje całą tabelę przystanków. Do takich wyszukiwań służą rozszerzenia dostarczane razem z PostgreSQL.

Kolejność podpowiedzi też ma znaczenie, bo pasażer czyta dwie lub trzy pierwsze. Podobny kłopot sprawia długa lista komunikatów: pobierana stronami przez `OFFSET` zwalnia wraz z numerem strony, a gdy w międzyczasie dojdzie nowy wpis, pokazuje jedną pozycję dwa razy. Zanim dołożysz zewnętrzną wyszukiwarkę, czyli drugi system, który trzeba zasilać danymi i pilnować, żeby nie odbiegał od bazy, sprawdź, ile da się zrobić w samym PostgreSQL. Zbudujesz tu wyszukiwanie nazw tolerujące literówki, zobaczysz, kiedy potrzebne jest wyszukiwanie pełnotekstowe, i przejdziesz na paginację z kursorem.

## 1. Wyszukiwarka przystanków odporna na literówki (`pg_trgm` + `GIN`)

Rozszerzenie **`pg_trgm`** rozbija napis na **trójgramy** (3-znakowe okna, np. `'  d'`, `' dw'`, `'dwo'`, `'wor'`, ...) i liczy miarę podobieństwa `similarity(a, b)` od `0.0` do `1.0`: udział wspólnych trójgramów we wszystkich trójgramach obu napisów. Literówka zmienia tylko kilka z nich, więc wynik pozostaje wysoki. Jak wyglądają trójgramy jednego słowa, pokaże funkcja `show_trgm` (po włączeniu rozszerzenia poleceniem `CREATE EXTENSION`; nasz schemat już to robi):

```sql
SELECT show_trgm('dworzec');
```

```text
                show_trgm
-----------------------------------------
 {"  d"," dw",dwo,"ec ",orz,rze,wor,zec}
(1 row)
```

`pg_trgm` dodaje na początku słowa dwie spacje, a na końcu jedną, dzięki czemu początek wyrazu waży więcej niż jego środek. Wielkość liter nie ma znaczenia.

Samo porównanie każdej nazwy z frazą wymagałoby przeczytania całej tabeli. **`GIN`** to indeks odwrócony: dla każdego trójgramu przechowuje listę wierszy, które go zawierają, podobnie jak skorowidz na końcu książki. Indeks **`GIN (nazwa gin_trgm_ops)`** (dopisek `gin_trgm_ops` mówi, że ma indeksować trójgramy) przyspiesza:

- operator podobieństwa **`%`** (domyślny próg `pg_trgm.similarity_threshold = 0.3`),
- oraz zwykłe wzorce ze środka słowa **`ILIKE '%fraza%'`** (których indeks B-Tree nie obsłuży), o ile fraza ma co najmniej 3 znaki. Z krótszej nie da się wyciąć trójgramu i baza przegląda cały indeks.

Przykład działa na tabeli **`sip.przystanki`** ([`sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql)).

W zapytaniu pod spodem operator `%` odsiewa nazwy zbyt mało podobne (i to on korzysta z indeksu), `similarity` liczy wynik do wyświetlenia, a `ORDER BY score DESC, id` stawia najlepsze dopasowania na początku i rozstrzyga remisy.

```sql
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS unaccent;

CREATE INDEX idx_przystanki_nazwa_trgm
    ON sip.przystanki USING gin (nazwa gin_trgm_ops);

SELECT
    kod,
    nazwa,
    round(similarity(nazwa, 'Dwozec Centraly')::numeric, 2) AS score
FROM sip.przystanki
WHERE nazwa % 'Dwozec Centraly'
ORDER BY score DESC, id
LIMIT 3;
```

Wynik z PostgreSQL 17 (węzeł i słupki znalezione mimo **literówki w obu słowach**):

```text
   kod    |        nazwa         | score
----------+----------------------+-------
 CENTR-00 | Dworzec Centralny    |  0.55
 CENTR-01 | Dworzec Centralny 01 |  0.48
 CENTR-02 | Dworzec Centralny 02 |  0.48
(3 rows)
```

`%` porównuje całe napisy, więc krótka fraza przy długiej nazwie dostaje niski wynik. Do podpowiadania w trakcie pisania lepiej pasuje operator `<%` (`word_similarity`), który szuka najlepiej dopasowanego fragmentu nazwy. Dla frazy `centraly` i nazwy `Dworzec Centralny` różnica jest duża: `similarity` daje 0,35, ledwo powyżej progu 0,3, a `word_similarity` 0,78.

```sql
SELECT nazwa, round(word_similarity('centraly', nazwa)::numeric, 2) AS score
FROM sip.przystanki
WHERE 'centraly' <% nazwa
ORDER BY score DESC, nazwa
LIMIT 3;
```

W tym warunku fraza stoi po lewej stronie, a nazwa po prawej. Operator `<%` ma osobny próg, `pg_trgm.word_similarity_threshold` (domyślnie 0,6). Na schemacie z części 2 zapytanie zwraca trzy nazwy zaczynające się od `Dworzec Centralny`, każdą z wynikiem 0,78, bo dopiski `01` i `- Peron 1` leżą poza dopasowanym fragmentem. O ich kolejności decyduje więc drugi klucz sortowania, `nazwa`.

### Polskie znaki: `unaccent`

Trójgramy `zwirki` i `żwirki` to dla bazy różne napisy. Rozszerzenie **`unaccent`** zamienia litery ze znakami diakrytycznymi na podstawowe: `unaccent('Żwirki i Wigury, Łódź')` zwraca `Zwirki i Wigury, Lodz`. Żeby wyszukiwanie ignorowało polskie znaki, trzeba przepuścić przez tę funkcję **obie strony** porównania, czyli i kolumnę, i frazę od użytkownika. Indeks na takim wyrażeniu wymaga jednego dodatkowego kroku, który pokazuje ćwiczenie 1.

### Kiedy `pg_trgm`, a kiedy Full-Text Search (`tsvector`)?

- **`pg_trgm` (+ `unaccent`):** do **krótkich nazw własnych** (przystanki, ulice, nazwiska, numery taborowe), gdzie użytkownik robi literówki i wpisuje fragmenty słów (*autouzupełnianie*).
- **Full-Text Search (wyszukiwanie pełnotekstowe, `to_tsvector` + `websearch_to_tsquery`):** do **dłuższych treści, np. komunikatów pasażerskich** (`sip.komunikaty.tresc`), gdzie liczą się całe wyrazy, odmiana językowa (słownik) i ranking trafności `ts_rank`. Standardowa instalacja nie ma konfiguracji dla języka polskiego: trzeba dodać słownik (np. Hunspell) albo użyć `simple`, które nie rozpoznaje odmiany.

Full-Text Search działa na dwóch typach. `tsvector` to przetworzony tekst: lista wyrazów wraz z ich pozycjami. `tsquery` to zapytanie, które operator `@@` dopasowuje do takiej listy, a `websearch_to_tsquery` buduje je z frazy wpisanej tak, jak w wyszukiwarce internetowej. Ograniczenie konfiguracji `simple` widać od razu:

```sql
SELECT to_tsvector('simple', 'Objazd linii 175, objazdy linii');

SELECT to_tsvector('simple', 'Objazdy linii 175') @@ websearch_to_tsquery('simple', 'objazd')     AS odmiana,
       to_tsvector('simple', 'Objazd linii 175')  @@ websearch_to_tsquery('simple', 'objazd 175') AS oba_slowa;
```

```text
                to_tsvector
--------------------------------------------
 '175':3 'linii':2,5 'objazd':1 'objazdy':4
(1 row)

 odmiana | oba_slowa
---------+-----------
 f       | t
(1 row)
```

Pierwszy wynik pokazuje, jak wygląda `tsvector`: wyrazy zapisane małymi literami i posortowane, każdy z numerami pozycji w tekście (`linii` występuje na drugiej i piątej). Liczba `175` też jest wyrazem.

`objazd` i `objazdy` są dla `simple` dwoma różnymi wyrazami, więc pierwsze porównanie daje fałsz. Drugie pokazuje, że kilka słów w zapytaniu oznacza „wszystkie muszą wystąpić”.

## 2. Paginacja kursorowa `keyset` zamiast `OFFSET`

Długiej listy nie wysyła się do aplikacji w całości, tylko stronami. Listę komunikatów lub historię kursów często stronicuje się za pomocą `ORDER BY utworzono_o DESC LIMIT 25 OFFSET 50000`.

> **Pułapka (`OFFSET` czyta i odrzuca pominięte wiersze):** PostgreSQL nie może przejść od razu do 50 000. pozycji. Musi odczytać `50 025` wierszy, odrzucić pierwsze `50 000` i zwrócić ostatnie `25`. Dodatkowo, jeśli między pobraniem strony 1 a strony 2 dyspozytor doda nowy komunikat na górze listy, `OFFSET` przesunie wszystkie rekordy o 1 i ostatni komunikat strony 1 pojawi się ponownie na stronie 2.

Rozwiązaniem jest **paginacja kursorowa (`keyset` / *seek pagination*)**: zamiast numeru strony klient przekazuje **kursor**, czyli znacznik czasu oraz unikalny `id` ostatniego wiersza z bieżącej strony, i prosi o wiersze mniejsze od tej pary. Pary porównuje się jak słowa: najpierw pierwszy element, a przy równości drugi. Pierwszą stronę pobiera to samo zapytanie bez warunku `WHERE`.

W naszym schemacie `sip.komunikaty` jest dopasowany do tego indeks złożony `CREATE INDEX idx_komunikaty_keyset ON sip.komunikaty (utworzono_o DESC, id DESC)`:

```sql
-- Kolejna strona po ostatnim widzianym wierszu (utworzono_o = '2026-12-19 08:00:00+00', id = 2):
SELECT id, trim(tresc) AS tresc, utworzono_o
FROM sip.komunikaty
WHERE (utworzono_o, id) < ('2026-12-19 08:00:00+00', 2)
ORDER BY utworzono_o DESC, id DESC
LIMIT 25;
```

Wynik z PostgreSQL 17:

```text
 id |                   tresc                    |      utworzono_o
----+--------------------------------------------+------------------------
  1 | Objazd linii 175 przez ul. Żwirki i Wigury | 2026-12-19 07:30:00+00
  3 | Zakończono remont torowiska linii 9        | 2026-12-18 16:00:00+00
(2 rows)
```

Dlaczego w kursorze jest para **`(utworzono_o, id)`**, a nie samo `utworzono_o`? Bo kilka komunikatów może mieć ten sam czas: `now()` zwraca chwilę rozpoczęcia transakcji, więc wszystkie wiersze wstawione w jednej transakcji dostają identyczną wartość. Unikalne `id` rozstrzyga remis i kolejność jest jednoznaczna. Baza trafia przez indeks od razu na właściwe miejsce, więc strona nr 10 000 kosztuje tyle co pierwsza.

Różnicę zmierzyliśmy na tabeli z milionem wierszy i indeksem `(utworzono_o DESC, id DESC)`, pobierając 25 wierszy po pięćsettysięcznym:

| Zapytanie | Przeczytane wpisy indeksu | Strony po 8 kB | Przykładowy czas |
|---|---|---|---|
| `LIMIT 25 OFFSET 500000` | 500 025 | 1919 | 37 ms |
| `WHERE (utworzono_o, id) < (...) LIMIT 25` | 25 | 4 | 0,09 ms |

Czasy zależą od maszyny, ale proporcja rośnie razem z numerem strony: `OFFSET` płaci za każdy pominięty wiersz, a `keyset` nie.

**Ograniczenia.** Nie da się przejść od razu do strony o podanym numerze, a jedynie do następnej lub poprzedniej. Kolumny kursora nie mogą być `NULL`. Czas w kursorze trzeba przekazać bez utraty dokładności: `Date` w JavaScripcie ma milisekundy, a `timestamptz` mikrosekundy, więc po takiej konwersji część wierszy zostanie pominięta lub powtórzona. Najprościej zwracać klientowi kursor jako nieprzezroczysty napis.

## Ćwiczenia

1. **Indeks na `unaccent(nazwa)`:** próbujesz wykonać `CREATE INDEX ON sip.przystanki USING gin (unaccent(nazwa) gin_trgm_ops);`, ale PostgreSQL odrzuca polecenie błędem `functions in index expression must be marked IMMUTABLE`. Dlaczego `unaccent` ma oznaczenie `STABLE` i jak przygotować funkcję `IMMUTABLE`, której można użyć w indeksie?
2. **Kierunki sortowania w `keyset`:** dlaczego zapytanie z warunkiem `WHERE (utworzono_o, id) < ($1, $2)` i `ORDER BY utworzono_o DESC, id ASC` (różne kierunki: `DESC` i `ASC`) **nie** użyje efektywnie porównania krotkowego `(a, b) < ($1, $2)`?

<details><summary>Rozwiązania referencyjne</summary>

1. Jednoargumentowe `unaccent(text)` jest `STABLE`, ponieważ szuka domyślnego słownika po bieżącym `search_path`. Dwuargumentową wersję ze wskazanym słownikiem można opakować we własną funkcję `IMMUTABLE`. Funkcję i słownik trzeba podać ze schematem, w którym zainstalowano rozszerzenie. Skrypt naszego schematu ustawia `search_path TO sip, public` przed `CREATE EXTENSION`, więc jest to `sip`. W innych bazach zwykle będzie to `public`, a sprawdzisz to w `psql` poleceniem `\dx`:
   ```sql
   CREATE OR REPLACE FUNCTION sip.f_unaccent(text)
   RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE STRICT AS
   $func$ SELECT sip.unaccent('sip.unaccent', $1) $func$;

   CREATE INDEX idx_przystanki_unaccent_trgm
       ON sip.przystanki USING gin (sip.f_unaccent(nazwa) gin_trgm_ops);
   ```

   Indeks zadziała tylko wtedy, gdy zapytanie użyje tego samego wyrażenia: `WHERE sip.f_unaccent(nazwa) % sip.f_unaccent($1)`. Oznaczenie `IMMUTABLE` to obietnica, której baza nie sprawdza. Po zmianie reguł słownika `unaccent` indeks trzeba przebudować (`REINDEX`).
2. Porównanie krotkowe `(a, b) < ($1, $2)` oznacza w SQL `(a < $1) OR (a = $1 AND b < $2)`, czyli zakłada ten sam kierunek malejący (`DESC, DESC`) na obu kolumnach. Przy `id ASC` wynik byłby po prostu błędny: po wierszu z `id = 5` należałoby pokazać wiersze o tym samym czasie i `id > 5`, a warunek wybiera te z `id < 5`, więc jedne się powtórzą, a inne znikną. Do tego indeks nie pozwala wtedy przejść jednym ciągiem w żądanej kolejności. W paginacji `keyset` ustaw jeden kierunek dla obu kolumn: `ORDER BY utworzono_o DESC, id DESC` (oraz taki sam porządek w indeksie).

</details>

## Ściągawka

| Potrzeba | Rozwiązanie w PostgreSQL |
|---|---|
| Autouzupełnianie przystanków z literówkami i `ILIKE '%...%'` | `pg_trgm` + `GIN (nazwa gin_trgm_ops)` + operator `%` / `ILIKE` |
| Ignorowanie polskich znaków (`ą→a`, `ł→l`) | Rozszerzenie `unaccent` (w indeksie przez funkcję `IMMUTABLE`) |
| Przeszukiwanie długich artykułów / regulaminów | Kolumna `tsvector` + indeks `GIN` + `websearch_to_tsquery` |
| Stronicowanie długich list w API | **Keyset**: `WHERE (ts, id) < ($1, $2) ORDER BY ts DESC, id DESC LIMIT N` |

## Podsumowanie

1. Rozszerzenie `pg_trgm` z indeksem `GIN` pozwala wyszukiwać nazwy mimo literówek i przyspiesza `ILIKE '%...%'` bez osobnego systemu do utrzymania.
2. Dołączaj unikalny `id` jako drugi element kursora w paginacji `keyset` (`(utworzono_o, id) < ($1, $2)`), i dopasuj do niego indeks B-Tree `(utworzono_o DESC, id DESC)`.
3. `OFFSET` zostaw do krótkich list, np. w panelach administracyjnych, gdzie przydaje się skok do wybranej strony.

<!-- nawigacja -->

---

**Poprzedni moduł:** [4. Widoki, widoki zmaterializowane i kolumny generowane](04-widoki-materializowane.md) · **Następny moduł:** [6. Indeksy z perspektywy programisty](06-indeksy.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
