---
id: "3"
title: "Świadoma denormalizacja i kiedy łamać 3NF"
difficulty: "advanced"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/02-normalizacja.md"
---

# 3. Świadoma denormalizacja i kiedy łamać 3NF

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [2. Normalizacja (1NF–3NF/BCNF) — *dlaczego* dzielimy tabele](02-normalizacja.md)
- **Cele nauki:**
  1. Odróżniać **wymaganą przez domenę kopię stanu z danej chwili (*snapshot*)** (np. cena i nazwa strefy na wystawionej fakturze lub mandacie) od błędu projektowego.
  2. Stosować denormalizację utrzymywaną przez sam silnik PostgreSQL (`GENERATED ALWAYS AS ... STORED` oraz `MATERIALIZED VIEW`).
  3. Znać koszt ręcznej denormalizacji (ryzyko rozjazdu danych i wzmożona rywalizacja o blokady na wierszu rodzica).

---

Skoro 3NF chroni przed sprzecznościami, to czy każda powtórzona wartość w bazie danych jest błędem? **Nie.** **Denormalizacja** to celowe powtórzenie informacji. Jest uzasadniona, gdy potrafisz powiedzieć, po co powielasz daną wartość i co pilnuje jej zgodności ze źródłem.

Powody bywają dwa i warto ich nie mylić. Pierwszy: kopia opisuje **inny fakt** niż oryginał, choć dziś ma tę samą wartość (cena w chwili zakupu a cena obowiązująca teraz). Drugi: kopia ma **przyspieszyć odczyt**, bo liczenie wartości za każdym razem od nowa jest za drogie. Pierwszy to poprawny model danych, drugi to optymalizacja, za którą płaci się przy każdym zapisie i ryzykiem, że kopia i źródło się rozjadą.

Szkodzą obie skrajności. Unikanie powtórzeń za wszelką cenę prowadzi do tego, że cenę zeszłorocznego biletu liczy się z dzisiejszego cennika i wychodzi zła kwota. Kopiowanie przy każdej okazji kończy się po roku trzema nazwami tego samego przystanku i licznikiem, który nie zgadza się z liczbą wierszy. Zobaczysz najpierw kopię, której wymaga sama dziedzina, potem dwa mechanizmy, w których wartość wylicza PostgreSQL, a na końcu pozornie niewinny licznik, który przy większym ruchu zamienia równoległe zapisy w kolejkę.

## 1. Snapshot historyczny — kiedy kopiowanie danych jest obowiązkiem biznesowym!

Tabela sprzedanych biletów jednorazowych musi pamiętać cenę i nazwę z chwili zakupu. Kolumny z przyrostkiem `_snap` (od *snapshot*, migawka) przechowują kopię, a klucz obcy `przystanek_pocz_id` nadal wskazuje przystanek w jego obecnym kształcie:

```sql
CREATE TABLE sip.sprzedane_bilety (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    przystanek_pocz_id      bigint REFERENCES sip.przystanki(id),
    -- Świadomy snapshot historyczny z chwili zakupu!
    przystanek_nazwa_snap   text NOT NULL,
    strefa_snap             smallint NOT NULL,
    cena_brutto_pln         numeric(8, 2) NOT NULL CHECK (cena_brutto_pln >= 0),
    kupiono_o               timestamptz NOT NULL DEFAULT now()
);
```

Gdyby `sprzedane_bilety` zawierały tylko klucz obcy do cennika i tabeli przystanków, po noworocznej podwyżce cen biletów z `4.40` na `5.00` oraz zmianie nazwy przystanku przez radę miasta wszystkie zeszłoroczne raporty księgowe i duplikaty faktur pokazałyby **nową cenę i nową nazwę**, niezgodną z wystawionymi dokumentami.

> **W produkcji:** jeśli trzeba wiedzieć *„jaka wartość obowiązywała w chwili zdarzenia?”*, skopiowanie tej wartości do rekordu zdarzenia (`*_snap`) **nie łamie spójności**. To inny fakt niż „jaka wartość obowiązuje teraz”. Baza nie pilnuje jednak, by nikt nie zmienił kopii później: trzeba odebrać aplikacji prawo `UPDATE` do tych kolumn albo dodać trigger.

## 2. Bezpieczna denormalizacja bez ryzyka rozjazdu danych

Gdy potrzebujesz przyspieszyć odczyty aktualnego stanu, a pomiar w `EXPLAIN (ANALYZE, BUFFERS)` pokazuje, że znormalizowane wyliczenie jest wąskim gardłem, wybieraj mechanizmy, w których wartość przelicza **sam PostgreSQL**, a nie kod w kilku miejscach aplikacji:

**`EXPLAIN (ANALYZE, BUFFERS)`** wykonuje zapytanie i pokazuje, co baza po kolei zrobiła, ile to trwało i ile stron danych przeczytała. Uczy tego część 3. Tu wystarczy zasada: najpierw pomiar, potem kopia.

1. **Kolumny generowane (`GENERATED ALWAYS AS (...) STORED`):** przeliczane przy każdym `INSERT`/`UPDATE`; bezpośredni zapis do takiej kolumny kończy się błędem (`Column "pelna_etykieta" is a generated column.`). W przykładzie operator `||` skleja teksty:
   ```sql
   ALTER TABLE sip.przystanki
       ADD COLUMN pelna_etykieta text
       GENERATED ALWAYS AS (kod || ' — ' || nazwa) STORED;
   ```
   Często trzyma się tak wektor wyszukiwania pełnotekstowego `tsvector` z indeksem `GIN`. Wyrażenie może korzystać tylko z kolumn tego samego wiersza i funkcji niezmiennych (`IMMUTABLE`). Dodanie takiej kolumny do istniejącej tabeli przepisuje ją w całości pod blokadą `ACCESS EXCLUSIVE`, więc na dużej tabeli produkcyjnej zatrzyma ruch.
2. **Widoki zmaterializowane (`MATERIALIZED VIEW` + `REFRESH ... CONCURRENTLY`):** zapisany wynik zapytania, przydatny w kosztownych raportach (np. średnia punktualność wszystkich linii z ostatnich 30 dni). Tabele transakcyjne zostają w 3NF, a raport czyta małą tabelę podsumowań. Dane są tak aktualne jak ostatnie odświeżenie, a `REFRESH` liczy całe zapytanie od nowa i trzeba go uruchamiać samemu. `CONCURRENTLY` nie blokuje odczytów, ale wymaga indeksu `UNIQUE` na widoku (szczegóły w części 3, moduł 4).

**Widok zmaterializowany** różni się od zwykłego widoku tym, że nie liczy zapytania przy każdym odczycie, tylko przechowuje jego wynik jak tabelę. Przykład: liczba kursów i średnie opóźnienie każdej linii.

```sql
CREATE MATERIALIZED VIEW sip.punktualnosc AS
SELECT linia_id, count(*) AS kursy, round(avg(opoznienie_sec)) AS srednie_sec
FROM sip.wykonane_kursy
GROUP BY linia_id;

CREATE UNIQUE INDEX ON sip.punktualnosc (linia_id);

REFRESH MATERIALIZED VIEW CONCURRENTLY sip.punktualnosc;
```

Po `CREATE` widok zawiera wynik z tej chwili. Nowe kursy nie pojawią się w nim, dopóki ktoś nie wykona `REFRESH`, np. zadanie uruchamiane co kilka minut. Bez indeksu `UNIQUE` wariant `CONCURRENTLY` kończy się błędem `cannot refresh materialized view "sip.punktualnosc" concurrently`.

## 3. Ciemna strona ręcznego licznika na rodzicu (pułapka blokad!)

Licznik w wierszu rodzica wygląda na najprostszą denormalizację z możliwych: zamiast za każdym razem wykonywać `count(*)` po tysiącach kursów, odczytujesz jedną liczbę. Kusi więc, by dodać do tabeli `sip.linie` kolumnę `liczba_wykonanych_kursow bigint` i podbijać ją przy każdym zapisie kursu: `UPDATE sip.linie SET liczba_wykonanych_kursow = liczba_wykonanych_kursow + 1 WHERE id = $1`.

> **Pułapka (gorący wiersz — *row lock contention*):** w PostgreSQL każdy `UPDATE` zakłada wyłączną blokadę wiersza do końca transakcji (i zapisuje nową wersję wiersza). Jeśli 200 autobusów tej samej linii `175` raportuje jednocześnie wykonanie odcinka i każda transakcja próbuje zaktualizować **ten sam jeden wiersz `linie.id = 1`**, transakcje ustawią się w kolejce i wykonają jedna po drugiej, a każda czekająca zajmuje połączenie z puli. Przy dłuższych transakcjach pula się wyczerpie i zaczną czekać także zapytania niezwiązane z licznikiem.

**Blokada** (*lock*) to mechanizm, którym baza nie pozwala dwóm transakcjom zmieniać tego samego naraz: druga czeka, aż pierwsza się zakończy. Gdy licznik naprawdę jest potrzebny, a zapisów dużo, stosuje się inne układy: okresowe przeliczanie (np. widok zmaterializowany) albo dopisywanie zmian jako osobnych wierszy i sumowanie ich przy odczycie.

## Ćwiczenia

1. **Snapshot vs klucz obcy:** w tabeli `wykonane_kursy` autobus linii `175` wykonał przejazd 10 listopada 2026 r., gdy operatorem linii była firma `MZA`. 1 stycznia 2027 r. obsługę linii `175` przejął w przetargu inny przewoźnik i zaktualizowano `sip.linie.przewoznik_id`. Jak zaprojektujesz model, aby raport rozliczeniowy za listopad 2026 r. nadal przypisywał listopadowe kursy firmie `MZA`?
2. **Checklista przed denormalizacją:** wymień trzy pytania, na które zespół powinien odpowiedzieć „tak” w przeglądzie architektury, zanim doda zdenormalizowaną kolumnę utrzymywaną ręcznie przez kod aplikacji.

<details><summary>Rozwiązania referencyjne</summary>

1. Są dwa warianty: albo zapisujesz `przewoznik_id` bezpośrednio w rekordzie zdarzenia `wykonane_kursy` (jako fakt historyczny: *kto faktycznie wykonał ten kurs*), albo modelujesz umowy przewozowe w czasie w osobnej tabeli `umowy_linii(linia_id, przewoznik_id, okres daterange)`. W systemach rozliczeniowych bezpośredni `przewoznik_id` na wykonanym kursie jest prostszy w odczycie i odporny na późniejsze korekty słownika linii. Umowy w czasie są potrzebne, gdy trzeba też znać operatora dla kursów jeszcze niewykonanych.
2. (a) Czy zmierzyliśmy problem w `EXPLAIN (ANALYZE, BUFFERS)` po dodaniu brakujących indeksów i usunięciu N+1? (b) Czy sprawdziliśmy, że `GENERATED ... STORED` ani `MATERIALIZED VIEW` nie rozwiązują tego problemu? (c) Czy mamy deterministyczny skrypt naprawczy (reconciliation query), który wykryje i przeliczy ewentualny rozjazd wartości?

</details>

## Ściągawka

| Technika | Kto pilnuje spójności? | Kiedy stosować |
|---|---|---|
| **Snapshot historyczny (`*_snap`)** | Aplikacja lub uprawnienia (wartości nie zmienia się po `INSERT`) | Faktury, bilety, mandaty, wykonane rozliczenia |
| **`GENERATED ALWAYS AS ... STORED`** | Silnik PostgreSQL, przy każdym zapisie | Wyliczenia z kolumn tego samego wiersza (np. `tsvector`, normalizacja kodu) |
| **`MATERIALIZED VIEW`** | `REFRESH MATERIALIZED VIEW CONCURRENTLY` | Kosztowne agregacje i raporty, które mogą być opóźnione |
| **Ręczna kolumna cache / licznik** | Kod aplikacji lub trigger (wysoki koszt zapisu) | Ostateczność po wyczerpaniu indeksów; uwaga na *lock contention* |

## Podsumowanie

1. Kopiowanie ceny, stawki VAT czy nazwy przystanku do dokumentu sprzedaży / zdarzenia historycznego zapisuje stan z chwili zdarzenia i nie jest błędem projektu.
2. Do przyspieszania odczytów zacznij od indeksów, a potem wybieraj mechanizmy zarządzane przez bazę (`GENERATED ... STORED`, `MATERIALIZED VIEW`).
3. Unikaj aktualizowania zdenormalizowanych liczników w wierszu rodzica przy każdym `INSERT` dziecka: jeden wiersz staje się kolejką dla wszystkich zapisów.

<!-- nawigacja -->

---

**Poprzedni moduł:** [2. Normalizacja (1NF–3NF/BCNF) — *dlaczego* dzielimy tabele](02-normalizacja.md) · **Następny moduł:** [4. Klucze główne: naturalne, syntetyczne i złożone](04-klucze-glowne.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
