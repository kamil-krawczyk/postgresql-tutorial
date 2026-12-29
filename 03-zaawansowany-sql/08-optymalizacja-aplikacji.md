---
id: "8"
title: "Optymalizacja typowych problemów aplikacyjnych"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/07-explain-analyze.md"
---

# 8. Optymalizacja typowych problemów aplikacyjnych

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [7. Czytanie `EXPLAIN (ANALYZE, BUFFERS)` bez bólu](07-explain-analyze.md)
- **Cele nauki:**
  1. Usuwać problem **N+1 zapytań** w kodzie Go za pomocą `JOIN` lub parametru tablicowego `= ANY($1::bigint[])`.
  2. Wiedzieć, kiedy kolumna **`FOREIGN KEY`** potrzebuje indeksu.
  3. Pisać warunki *SARGable* (*search argument able*: takie, które mogą skorzystać z indeksu) oraz unikać kosztownego `COUNT(*)` na wielomilionowych tabelach.

---

Zanim zaczniesz rozbudowywać serwer bazy, sprawdź kilka błędów, które powtarzają się na styku aplikacji i SQL. Każdy z nich na małych danych testowych jest niewidoczny, a na produkcyjnych potrafi wydłużyć żądanie wielokrotnie.

Typowa scena: strona z listą linii ładuje się sekundę, serwer bazy ma wolne zasoby, a w logu wolnych zapytań nie ma niczego, bo żadne pojedyncze zapytanie nie trwa długo. Winny bywa sposób, w jaki aplikacja korzysta z bazy, np. kilkadziesiąt drobnych zapytań w pętli. Na styku aplikacji i SQL powtarzają się też inne błędy: usunięcie jednego wiersza, które przegląda ogromną tabelę, funkcja nałożona na kolumnę, która wyłącza indeks, albo licznik wszystkich wierszy przy każdym odświeżeniu listy. W module przejdziesz przez te cztery przypadki i przy każdym zobaczysz, po czym go poznać i czym go zastąpić.

## 1. Problem N+1 zapytań w pętli aplikacji

Endpoint pobiera `1` zapytaniem listę 50 aktywnych linii (`SELECT id, numer FROM sip.linie`), a następnie w pętli `for _, l := range linie` wykonuje `50` osobnych zapytań o warianty każdej linii (`SELECT * FROM sip.warianty_trasy WHERE linia_id = $1`). Przy opóźnieniu sieciowym `0.8 ms` na jedno zapytanie sama komunikacja zajmuje ok. 40 ms, a połączenie z puli (zbioru otwartych połączeń, które aplikacja wykorzystuje wielokrotnie) jest przez ten czas zajęte. Nazwa „N+1” bierze się stąd, że do jednego zapytania o listę dochodzi N zapytań o szczegóły, więc koszt rośnie razem z liczbą wierszy. **ORM-y** (biblioteki, które mapują tabele na obiekty w kodzie) robią to często bez widocznej pętli, przy odczycie powiązanego obiektu. Najłatwiej to wykryć, licząc w logach zapytania wykonane podczas jednego żądania.

Dwa rozwiązania wykonują **1 lub 2 zapytania** niezależnie od liczby linii:

1. **Jedno zapytanie `JOIN`** (lub `jsonb_agg` z modułu 3),
2. **Dwa zapytania ze zbiorem ID przekazanym przez `= ANY($1::bigint[])`** i złożenie mapy `map[int64][]Wariant` w pamięci Go. `JOIN` powtarza dane linii przy każdym wariancie, więc przy szerokich wierszach lub kilku listach podrzędnych ta wersja przesyła mniej danych:
   ```sql
   -- Zapytanie nr 2 pobiera hurtowo warianty dla wszystkich 50 linii naraz!
   SELECT id, linia_id, kierunek
   FROM sip.warianty_trasy
   WHERE linia_id = ANY($1::bigint[])
   ORDER BY linia_id, id;
   ```

   `$1` to jeden parametr będący tablicą, więc aplikacja przekazuje całą listę `id` naraz, a tekst zapytania jest taki sam dla 3 i dla 300 linii. Przy `IN ($1, $2, ...)` tekst zmieniałby się z każdą długością listy. W Go przechodzisz potem raz po wyniku i dopisujesz każdy wariant do listy pod kluczem `linia_id`.

## 2. Brakujące indeksy na kolumnach `FOREIGN KEY`!

> **Pułapka (PostgreSQL NIE tworzy automatycznie indeksów na `FOREIGN KEY`):** baza zakłada indeks po stronie rodzica (`PRIMARY KEY` / `UNIQUE`), ale **nie** na kolumnie klucza obcego w tabeli dziecka.

Klucz obcy działa w obie strony: przy wstawianiu dziecka baza sprawdza, czy rodzic istnieje (to robi indeks klucza głównego), a przy usuwaniu rodzica szuka dzieci, które na niego wskazują. Ten drugi kierunek, podobnie jak `JOIN` od rodzica do dzieci, potrzebuje indeksu po stronie dziecka.

Załóżmy, że w 20-milionowej tabeli `czasy_przystankow` jest `przystanek_id REFERENCES sip.przystanki(id)`, ale brakuje `CREATE INDEX ON sip.czasy_przystankow (przystanek_id)`.
Gdy dyspozytor usunie **jeden** nieużywany tymczasowy przystanek (`DELETE FROM sip.przystanki WHERE id = 999`), PostgreSQL musi sprawdzić, czy żaden wiersz dziecka na niego nie wskazuje — i wykona **pełny `Seq Scan` wszystkich 20 milionów wierszy `czasy_przystankow`**, trzymając w tym czasie blokadę usuwanego wiersza. W naszym [`sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql) klucze obce w dużych tabelach mają indeks albo są pierwszą kolumną złożonego `PRIMARY KEY`, jak `wariant_id` w `(wariant_id, kolejnosc)`. Bez pełnego indeksu zostały m.in. `linie.przewoznik_id`, `tablice.przystanek_id` i `komunikaty.przystanek_id`. To małe tabele, w których przegląd całości jest tani, ale przy większej skali trzeba by je uzupełnić.

## 3. Warunki SARGable (funkcja na kolumnie wyłącza indeks!)

Dwa zapytania szukają kursów z dnia `2026-12-19` na zaindeksowanej kolumnie `odjazd_o timestamptz`:

```sql
-- ŹLE (nie-SARGable!): funkcja wywołana na kolumnie zmusza bazę do przeliczenia każdego wiersza (Seq Scan!)
SELECT * FROM sip.wykonane_kursy
WHERE date_trunc('day', odjazd_o AT TIME ZONE 'Europe/Warsaw') = '2026-12-19';

-- DOBRZE (SARGable!): czysta kolumna po lewej stronie, zakres policzony raz po prawej stronie -> czysty Index Scan!
SELECT * FROM sip.wykonane_kursy
WHERE odjazd_o >= TIMESTAMPTZ '2026-12-19 00:00:00 Europe/Warsaw'
  AND odjazd_o <  TIMESTAMPTZ '2026-12-20 00:00:00 Europe/Warsaw';
```

`TIMESTAMPTZ '2026-12-19 00:00:00 Europe/Warsaw'` to północ w Warszawie, czyli w grudniu 23:00 UTC poprzedniego dnia. Oba zapytania zwracają na danych startowych te same 6 wierszy, a różnica leży w planie. Na tak małej tabeli planer przeczyta ją w obu przypadkach w całości, więc żeby to zobaczyć, ustaw w sesji testowej `SET enable_seqscan = off;` (zniechęca planer do `Seq Scan`) i porównaj `EXPLAIN` obu zapytań: pierwsze nadal pokazuje `Seq Scan`, bo nie ma czym go zastąpić, a drugie korzysta z indeksu `idx_wykonane_kursy_linia_odjazd`. Po teście wróć do ustawień przez `RESET enable_seqscan;`.

Indeks jest posortowany według wartości kolumny, a nie wyniku funkcji, więc przy pierwszym zapytaniu nie wiadomo, w którym miejscu go zacząć czytać. Planer nie ma też statystyk dla takiego wyrażenia i zakłada stały odsetek pasujących wierszy (0,5%), co psuje dalszą część planu.

Ta sama reguła dotyczy wyszukiwania bez rozróżniania wielkości liter: `WHERE lower(kod) = lower($1)` użyje indeksu tylko wtedy, gdy założysz **indeks wyrażeniowy** na tym samym wyrażeniu: `CREATE UNIQUE INDEX idx_przystanki_kod_lower ON sip.przystanki (lower(kod));`.

## 4. `SELECT *`, sprawdzanie istnienia (`EXISTS`) i pułapka dokładnego `COUNT(*)`

- **Zamiast `SELECT COUNT(*) > 0` używaj `SELECT EXISTS (SELECT 1 FROM ... WHERE ...)`** — `COUNT(*)` liczy wszystkie dopasowania, a `EXISTS` kończy po **pierwszym**:
  ```sql
  SELECT EXISTS (SELECT 1 FROM sip.wykonane_kursy WHERE linia_id = 1);
  ```
- **Nie licz dokładnego `SELECT COUNT(*) FROM pozycje_pojazdow`** tylko po to, by wyświetlić w paginacji UI napis *„Strona 1 z 4 821 903”*. PostgreSQL nie przechowuje dokładnej liczby wierszy, bo dzięki **MVCC** (wielu wersjom tego samego wiersza, część 4) każda transakcja może widzieć inną. Dokładne `COUNT(*)` bez wąskiego filtra przegląda więc tabelę lub cały indeks. W interfejsie użytkownika stosuj paginację `keyset` („Pokaż starsze” — pobierając `LIMIT 26` dla strony 25-elementowej, żeby wiedzieć, czy istnieje kolejna strona), a przybliżoną wielkość tabeli odczytaj z katalogu systemowego (`SELECT reltuples::bigint FROM pg_class WHERE oid = 'sip.przystanki'::regclass;`). Wartość pochodzi z ostatniego `ANALYZE` lub `VACUUM` (`-1` oznacza, że żadnego jeszcze nie było), a dla tabeli partycjonowanej trzeba zsumować partycje.

## Ćwiczenia

1. **Przepisanie warunku na SARGable:** popraw zapytanie `SELECT * FROM sip.czasy_przystankow WHERE odjazd + INTERVAL '10 minutes' >= INTERVAL '08:00:00'` tak, aby mogło użyć indeksu na kolumnie `odjazd`.
2. **Czy ten FK potrzebuje osobnego indeksu?** Tabela `sip.wariant_przystanki` ma `PRIMARY KEY (wariant_id, kolejnosc)` oraz dwa klucze obce: `wariant_id` i `przystanek_id`. Który z tych dwóch kluczy obcych jest już pokryty przez `PRIMARY KEY`, a dla którego trzeba było dopisać osobny `CREATE INDEX`?

<details><summary>Rozwiązania referencyjne</summary>

1. Przenosimy arytmetykę na prawą stronę (na stały parametr), zostawiając po lewej samą kolumnę `odjazd`:
   ```sql
   SELECT * FROM sip.czasy_przystankow
   WHERE odjazd >= INTERVAL '08:00:00' - INTERVAL '10 minutes';
   ```
2. Indeks B-Tree dla `PRIMARY KEY (wariant_id, kolejnosc)` ma `wariant_id` na **pierwszej (wiodącej) pozycji**, więc obsługuje zapytania `WHERE wariant_id = $1` — zakładanie drugiego indeksu na samo `(wariant_id)` niczego by nie dodało. Osobnego indeksu wymagał drugi klucz obcy: `CREATE INDEX idx_wariant_przystanki_przystanek ON sip.wariant_przystanki (przystanek_id)`.

</details>

## Ściągawka

| Antywzorzec zapytania | Zamiennik |
|---|---|
| Pętla zapytań w Go (N+1) | `JOIN` lub jedno hurtowe `WHERE rodzic_id = ANY($1::bigint[])` |
| Brak indeksu na kolumnie `FOREIGN KEY` | Indeks B-Tree na FK w dużej tabeli (chyba że FK otwiera już indeks złożony) |
| `WHERE date(ts) = '2026-12-19'` | `WHERE ts >= '2026-12-19 00:00...' AND ts < '2026-12-20 00:00...'` |
| `WHERE lower(email) = $1` na zwykłym indeksie | Indeks wyrażeniowy `CREATE INDEX ... ON t (lower(email))` |
| `SELECT count(*) > 0 FROM ...` | `SELECT EXISTS (SELECT 1 FROM ... WHERE ...)` |
| `COUNT(*)` dla przycisku „Następna strona” | Pobierz `LIMIT (pageSize + 1)` z paginacją `keyset` |

## Podsumowanie

1. Zanim zaczniesz dostrajać parametry serwera PostgreSQL, usuń zapytania w pętlach (N+1) i sprawdź indeksy na kluczach obcych dużych tabel.
2. Zostawiaj indeksowaną kolumnę w `WHERE` bez funkcji i działań, przenosząc obliczenia dat i przedziałów na prawą stronę.
3. Używaj `EXISTS` do sprawdzania obecności wiersza i wzorca `LIMIT N+1` w paginacji zamiast kosztownego `COUNT(*)`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [7. Czytanie `EXPLAIN (ANALYZE, BUFFERS)` bez bólu](07-explain-analyze.md) · **Następny moduł:** [9. Partycjonowanie tabel i retencja dużych danych](09-partycjonowanie.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
