---
id: "4"
title: "Widoki, widoki zmaterializowane i kolumny generowane"
difficulty: "intermediate"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/03-jsonb-tablice.md"
---

# 4. Widoki, widoki zmaterializowane i kolumny generowane

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [3. Praca z `JSONB`, tablicami i payloadami API](03-jsonb-tablice.md)
- **Cele nauki:**
  1. Odróżniać zwykły widok **`VIEW`** (zapisane zapytanie bez własnych danych) od **`MATERIALIZED VIEW`** (wynik zapisany na dysku, z własnymi indeksami).
  2. Odświeżać widoki zmaterializowane **bez blokowania odczytów API** za pomocą `REFRESH MATERIALIZED VIEW CONCURRENTLY`.
  3. Używać kolumn generowanych (`GENERATED ALWAYS AS ... STORED`) do wyliczeń w obrębie jednego wiersza.

---

Gdy to samo złączenie pięciu tabel pojawia się w API, w panelu dyspozytora i w raportach, poprawka w jednym miejscu nie trafia do pozostałych. **Widok** (`VIEW`) rozwiązuje ten problem: to zapytanie `SELECT` zapisane w bazie pod nazwą, z którego korzysta się jak z tabeli.

Widok nie przyspiesza jednak wolnego zapytania, bo baza wstawia jego definicję do każdego `SELECT` i za każdym razem wykonuje od nowa. Gdy raport punktualności liczony z milionów kursów ma się otwierać szybko, trzeba zapisać sam wynik, a do tego służy **widok zmaterializowany** (`MATERIALIZED VIEW`).

Częste obejścia to pamięć podręczna w aplikacji albo tabela z podsumowaniami uzupełniana z kodu. Oba działają, ale sam musisz pilnować, kiedy dane się zestarzały i kto je przeliczy. W module porównasz trzy narzędzia wbudowane w bazę: zwykły widok, widok zmaterializowany odświeżany bez blokowania odczytów i kolumnę generowaną, która wylicza wartość w obrębie jednego wiersza. Każde z nich inaczej dzieli koszt między zapis a odczyt i w innym stopniu gwarantuje aktualność.

## 1. Zwykły `VIEW` vs `MATERIALIZED VIEW` (`CONCURRENTLY`)

- **`CREATE VIEW`:** zwraca aktualne dane i nie zajmuje miejsca na dysku, ale każdy odczyt wykonuje całe złączenia i agregacje. Przydaje się, gdy kilka zapytań lub raportów ma korzystać z tej samej definicji.
  > **Pułapka („widok na widoku na widoku”):** unikaj wielu warstw widoków. Zapytanie o dwie kolumny może wykonywać kilkanaście złączeń ukrytych w niższych warstwach. Planer usuwa zbędny `LEFT JOIN` tylko wtedy, gdy unikalny klucz gwarantuje, że złączenie nie zmieni liczby wierszy.
- **`CREATE MATERIALIZED VIEW`:** wykonuje zapytanie raz i **zapisuje wynik na dysku**, jak w tabeli, na której można zakładać indeksy. Odczyt sięga do gotowych wierszy, ale dane pochodzą z ostatniego odświeżenia. Uruchamia je worker lub cron, np. co kilka minut; PostgreSQL sam tego nie robi.

Zwykły widok wygląda tak. Ukrywa złączenie linii z przewoźnikiem:

```sql
CREATE VIEW sip.v_linie AS
SELECT l.id, l.numer, p.nazwa AS przewoznik
FROM sip.linie AS l
JOIN sip.przewoznicy AS p ON p.id = l.przewoznik_id;

SELECT * FROM sip.v_linie WHERE numer = '175';
```

```text
 id | numer |         przewoznik
----+-------+-----------------------------
  1 | 175   | Miejskie Zakłady Autobusowe
(1 row)
```

Widok nie przechowuje tych wierszy. PostgreSQL wstawia jego definicję w miejsce nazwy i planuje całość razem z warunkiem zapytania, więc `WHERE numer = '175'` może skorzystać z indeksu na `sip.linie.numer` tak samo jak w zapytaniu pisanym ręcznie. Z tego samego powodu koszt widoku jest dokładnie kosztem zapytania, które się w nim kryje.

Przykład liczy punktualność z tabeli `sip.wykonane_kursy` (z kolumną **`odjazd_o`**, zgodnie z [`01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql)).

Zapytanie w definicji grupuje kursy po dniu i linii (`GROUP BY 1, 2` oznacza pierwszą i drugą kolumnę z listy `SELECT`), liczy je i uśrednia opóźnienie w sekundach. Ujemna średnia oznacza, że kursy odjeżdżały przed czasem.

```sql
CREATE MATERIALIZED VIEW sip.mv_punktualnosc_dzienna AS
SELECT
    (odjazd_o AT TIME ZONE 'Europe/Warsaw')::date AS dzien,
    linia_id,
    count(*) AS kursy,
    round(avg(opoznienie_sec)) AS sr_opoznienie_sec
FROM sip.wykonane_kursy
GROUP BY 1, 2;

-- Obowiązkowy UNIQUE INDEX, jeśli chcemy odświeżać widok bez blokowania SELECT-ów!
CREATE UNIQUE INDEX idx_mv_punktualnosc_pk
    ON sip.mv_punktualnosc_dzienna (dzien, linia_id);

-- Odświeżenie w tle bez blokady ACCESS EXCLUSIVE:
REFRESH MATERIALIZED VIEW CONCURRENTLY sip.mv_punktualnosc_dzienna;

SELECT * FROM sip.mv_punktualnosc_dzienna ORDER BY linia_id;
```

Wynik z PostgreSQL 17 (`dzien` jest dniem w strefie `Europe/Warsaw`; w UTC kursy tuż po północy trafiłyby do poprzedniego dnia):

```text
   dzien    | linia_id | kursy | sr_opoznienie_sec
------------+----------+-------+-------------------
 2026-12-19 |        1 |     3 |               100
 2026-12-19 |        2 |     1 |               420
 2026-12-19 |        3 |     2 |               -30
(3 rows)
```

Kursy zapisane po odświeżeniu nie pojawią się w widoku, dopóki nie uruchomisz kolejnego `REFRESH`. PostgreSQL nie przechowuje też czasu ostatniego odświeżenia. Jeśli użytkownik raportu ma widzieć „dane z godz. 14:15”, tę godzinę musi zapisać proces, który odświeża widok.

> **Pułapka (`REFRESH` bez `CONCURRENTLY` blokuje odczyty):** zwykłe `REFRESH MATERIALIZED VIEW` zakłada blokadę `ACCESS EXCLUSIVE`, więc do końca przeliczania wszystkie odczyty raportu czekają. Z **`CONCURRENTLY`** baza liczy nowy wynik obok, porównuje go ze starym po unikalnym indeksie (`idx_mv_punktualnosc_pk`) i zapisuje tylko różnice, a odczyty działają dalej. Zapytanie nadal liczy się w całości, a samo odświeżenie trwa dłużej i przy wielu zmianach zostawia martwe wiersze. Dwa odświeżenia tego samego widoku nie wykonują się równolegle: drugie czeka na pierwsze.

## 2. Kolumny generowane (`GENERATED ALWAYS AS ... STORED`)

Czasem problem jest mniejszy: aplikacja przechowuje dystans w metrach, a w wielu miejscach potrzebuje kilometrów. Gdy wartość zależy tylko od innych kolumn **tego samego wiersza**, wystarczy **kolumna generowana**, bez widoku i **triggera** (funkcji, którą baza uruchamia sama przy zapisie). Baza wylicza ją przy każdym `INSERT` i `UPDATE`, a `STORED` oznacza, że wynik zapisuje w wierszu:

```sql
ALTER TABLE sip.wariant_przystanki
    ADD COLUMN dystans_km numeric(6, 2)
    GENERATED ALWAYS AS (round(dystans_m / 1000.0, 2)) STORED;
```

Od tej chwili `dystans_km` czyta się jak zwykłą kolumnę i można ją indeksować, ale nie można jej ustawić. Próba `UPDATE sip.wariant_przystanki SET dystans_km = 1` kończy się błędem `column "dystans_km" can only be updated to DEFAULT`, więc nie da się rozjechać metrów z kilometrami.

Wyrażenie może używać tylko funkcji `IMMUTABLE`. PostgreSQL dzieli funkcje na trzy klasy zmienności: `IMMUTABLE` dla tych samych argumentów zawsze daje ten sam wynik (`round`, `lower`), `STABLE` daje ten sam wynik w obrębie jednego zapytania, ale może zależeć od ustawień sesji lub zawartości bazy, a `VOLATILE` może dać inny przy każdym wywołaniu (`random()`). Dlaczego ma to znaczenie? Bo wartość `STORED` jest obliczana raz, podczas zapisu wiersza. `now()` i `current_date` dałyby z czasem inną wartość niż ta zapisana, dlatego baza odrzuca je błędem `generation expression is not immutable` (z podobnego powodu w widoku wyżej jawnie podaliśmy strefę `odjazd_o AT TIME ZONE 'Europe/Warsaw'`, ponieważ wyciąganie daty z `timestamptz` bez jawnej strefy zależy od ustawienia sesji `TimeZone`). `ALTER TABLE` z taką kolumną przepisuje całą tabelę pod blokadą. PostgreSQL 18 dodał kolumny `VIRTUAL`, liczone przy odczycie, które tego nie wymagają. Są tam domyślne, więc jeśli chcesz zapisywać wartość, słowo `STORED` trzeba podać jawnie.

## Ćwiczenia

1. **Warunek dla `REFRESH ... CONCURRENTLY`:** masz widok zmaterializowany i wywołujesz `REFRESH MATERIALIZED VIEW CONCURRENTLY`, ale PostgreSQL zwraca błąd `cannot refresh materialized view "..." concurrently`. Jakie dwa wymagania musi spełniać indeks na tym widoku?
2. **Dobór narzędzia:** dopasuj `VIEW`, `MATERIALIZED VIEW` lub `GENERATED ... STORED` do trzech zadań: (a) wektor pełnotekstowy `to_tsvector('simple', kod || ' ' || nazwa)` na każdym wierszu `sip.przystanki`, (b) miesięczny ranking najbardziej opóźnionych linii liczony ze 100 mln wierszy, odświeżany raz na kwadrans, (c) proste ukrycie złączenia `linie + przewoznicy` zawsze ze świeżymi danymi.

<details><summary>Rozwiązania referencyjne</summary>

1. Na widoku zmaterializowanym musi istnieć przynajmniej jeden indeks **`UNIQUE`**, który (a) jest zbudowany na samych kolumnach i obejmuje wszystkie wiersze widoku oraz (b) **nie** jest indeksem częściowym (nie ma klauzuli `WHERE`) ani wyrażeniowym. Ponadto sam widok musi być już wcześniej wypełniony danymi (nie `WITH NO DATA`).
2. (a) `GENERATED ALWAYS AS (to_tsvector('simple', kod || ' ' || nazwa)) STORED` + indeks `GIN`.
   (b) `MATERIALIZED VIEW` z `UNIQUE INDEX` i `REFRESH ... CONCURRENTLY` co 15 minut.
   (c) Zwykły `VIEW`.

</details>

## Ściągawka

| Mechanizm | Świeżość danych | Koszt odczytu | Koszt zapisu do tabel bazowych |
|---|---|---|---|
| **`VIEW`** | Zawsze aktualne | Pełne wykonanie zapytania | Zerowy |
| **`MATERIALIZED VIEW`** | Stan z ostatniego `REFRESH` | Odczyt gotowych wierszy (z własnymi indeksami) | Zerowy (koszt ponosisz przy `REFRESH`) |
| **`GENERATED ... STORED`** | Zawsze aktualne | Jak zwykła kolumna | Niewielki przy `INSERT`/`UPDATE` wiersza |

## Podsumowanie

1. Zwykły `VIEW` porządkuje kod SQL, ale nie buforuje wyników; do zapamiętania kosztownych agregacji służy `MATERIALIZED VIEW`.
2. Jeśli widok zmaterializowany jest czytany podczas odświeżania, załóż na nim `UNIQUE INDEX` i odświeżaj go z **`CONCURRENTLY`**.
3. Do wyliczeń i indeksowanych pól pochodnych wewnątrz pojedynczego wiersza stosuj kolumny `GENERATED ALWAYS AS (...) STORED`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [3. Praca z `JSONB`, tablicami i payloadami API](03-jsonb-tablice.md) · **Następny moduł:** [5. Wyszukiwanie tekstowe i paginacja `keyset`](05-wyszukiwanie-paginacja.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
