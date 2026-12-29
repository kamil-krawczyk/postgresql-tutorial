---
id: "2"
title: "Typy danych w PostgreSQL — świadomy wybór"
difficulty: "beginner"
section: "01-podstawy"
---

# 2. Typy danych w PostgreSQL — świadomy wybór

## Informacje o module

- **Poziom trudności:** beginner
- **Wymagania wstępne:** [1. Start z PostgreSQL i architektura logiczna](01-start-podman-psql.md)
- **Cele nauki:**
  1. Dobierać typy liczb (dlaczego do pieniędzy `numeric`, a nie `float`).
  2. Rozumieć, dlaczego w PostgreSQL zwykle wybieramy `text` zamiast `varchar(n)`.
  3. Poprawnie modelować czas: **`timestamptz`** dla zdarzeń oraz **`interval`** dla kursów nocnych po północy (`25:15:00`).
  4. Wiedzieć, kiedy wybrać tabelę słownikową lub `text + CHECK` zamiast `ENUM`.

---

Każda kolumna ma typ, a typ decyduje o trzech rzeczach: jakie wartości baza w ogóle przyjmie, jak je porównuje i sortuje oraz ile zajmują miejsca. Zły wybór rzadko widać od razu. Wychodzi po miesiącach, gdy suma w raporcie różni się o grosz albo nocny kurs ląduje w złym dniu, a tabela ma już miliony wierszy i zmiana typu jest kosztowna. Dlatego warto poświęcić temu chwilę przed pierwszym `CREATE TABLE`.

W przykładach pojawia się zapis `wartość::typ`. To **rzutowanie**, czyli polecenie „potraktuj tę wartość jako podany typ”: `'25:15:00'::interval`.

Typ jest też najtańszą regułą, jaką możesz zapisać. Kolumna `numeric` nie przyjmie wpisu „ok. 5”, kolumna `date` nie przyjmie 30 lutego, i to niezależnie od tego, czy zapis idzie z aplikacji, ze skryptu importu, czy z ręcznej poprawki. Pieniądze w typie zmiennoprzecinkowym, czas bez strefy i godziny rozkładu po północy to trzy miejsca, w których pozornie działający projekt zaczyna po cichu kłamać. Przejdziesz kolejno przez liczby, tekst i czas, a na końcu przez wybór między typem wyliczeniowym, warunkiem `CHECK` i osobną tabelą dla kolumn o krótkiej liście wartości.

## 1. Liczby: dlaczego `float` psuje ceny biletów

PostgreSQL ma trzy rodziny typów liczbowych. **Całkowite** (`smallint`, `integer`, `bigint`) przechowują liczby bez części ułamkowej. **Zmiennoprzecinkowe** (`real`, `double precision`, nazywany też `float8`) przechowują przybliżenia i są szybkie. **`numeric`** przechowuje liczby dziesiętne dokładnie.

Liczby zmiennoprzecinkowe zapisują wartości w formacie binarnym IEEE 754, więc ułamków dziesiętnych jak `0.1` czy `0.2` nie zapisują dokładnie, tak samo jak ułamka 1/3 nie da się zapisać skończoną liczbą cyfr po przecinku. Dla współrzędnych i przybliżonych statystyk to nie problem. Przy **cenach biletów i rozliczeniach** błędy sumują się, a porównanie kwot przez `=` zawodzi: dla `float8` warunek `0.1 + 0.2 = 0.3` jest fałszywy, a dla `numeric` prawdziwy.

Wynik z PostgreSQL 17:

```sql
SELECT
    (0.1::float8 + 0.2::float8)            AS zle_float,
    (0.1::numeric(10,2) + 0.2::numeric(10,2)) AS dobry_numeric;
```

```text
      zle_float      | dobry_numeric
---------------------+---------------
 0.30000000000000004 |          0.30
(1 row)
```

Zapis `numeric(10, 2)` ma dwie liczby: **precyzję** (ile cyfr łącznie) i **skalę** (ile z nich po przecinku). Taka kolumna mieści kwoty do `99999999.99`. Większa wartość kończy się błędem `numeric field overflow`, a nadmiar cyfr po przecinku jest zaokrąglany bez ostrzeżenia: `2.505` zapisze się jako `2.51`.

`numeric` liczy dokładnie, ale wolniej niż typy całkowite i zmiennoprzecinkowe, bo działania wykonuje oprogramowanie, a nie instrukcje procesora. Do identyfikatorów i liczników używaj `smallint`, `integer` lub `bigint` (zwykle `bigint GENERATED ALWAYS AS IDENTITY` dla `id`). Różnią się zakresem: `integer` kończy się na około 2,1 miliarda i po jego przekroczeniu dostaniesz błąd `integer out of range`. Tabela zdarzeń potrafi tyle zebrać, a zmiana typu kolumny `id` na działającej bazie jest trudna, dlatego dla kluczy domyślnym wyborem jest `bigint`.

## 2. Tekst: `text` vs `varchar(n)`

Na tekst są dwa główne typy: `text` (dowolna długość) i `varchar(n)` (najwyżej `n` znaków). W starszych poradnikach często widać `varchar(255)` albo `varchar(50)`, bo w niektórych bazach dobór długości miał wpływ na wydajność. W PostgreSQL `text` i `varchar(n)` mają **tę samą reprezentację na dysku**, więc limit nie przyspiesza zapytań. Zgadnięty limit szkodzi za to wtedy, gdy trafi się dłuższa nazwa: zapis kończy się błędem `value too long for type character varying(50)`.

Używaj `text`, a gdy limit długości wynika z wymagań (np. kod przystanku), zapisz go jako `CHECK (char_length(kod) BETWEEN 1 AND 20)`. **`CHECK`** to warunek, który każdy zapisywany wiersz musi spełniać (więcej w następnym module). Może on określić także minimalną długość lub format. Łatwiej też taki limit później zmienić. Zwiększenie `n` w `varchar(n)` nie przepisuje tabeli, ale zmniejszenie przepisuje ją pod blokadą, która wstrzymuje też odczyty. Nowy `CHECK` tylko przegląda tabelę (choć pod tą samą blokadą), a dodany z `NOT VALID` i sprawdzony później przez `VALIDATE CONSTRAINT` nie blokuje zapisów na czas tego sprawdzania.

> **Pułapka:** przy zapisie do kolumny `varchar(3)` za długi tekst daje błąd, ale jawne rzutowanie `'ABCDEF'::varchar(3)` po cichu obcina go do `ABC`.

## 3. Czas: `timestamptz` i pułapka kursu nocnego (`25:15:00`)

W systemach informacji pasażerskiej występują **dwa różne pojęcia czasu**:

1. **Konkretny moment na osi czasu** (np. kiedy pojazd wysłał pozycję GPS, kiedy dyspozytor zapisał komunikat) → **`timestamptz`**. Mimo nazwy typ nie zapisuje strefy: przechowuje moment w UTC (czasie uniwersalnym, bez czasu letniego i przesunięć krajowych) i przy odczycie przelicza go na strefę ustawioną w sesji. Ten sam zapisany moment `2026-12-19 08:00:00+01` sesja ze strefą `UTC` pokaże jako `07:00:00+00`, a sesja `Europe/Warsaw` jako `08:00:00+01`. Jeśli potrzebna jest strefa, w której zdarzenie powstało, zapisz ją w osobnej kolumnie. Typ `timestamp` (bez `tz`) zachowa się gorzej: z tej samej wartości odrzuci `+01` i zapisze samo `08:00:00`, po czym nie wiadomo, o którą ósmą chodziło.
2. **Godzina w rozkładzie jazdy względem doby rozkładowej** — autobus nocny wyjeżdża o `23:50`, a na pętlę dojeżdża o **`25:15:00`**, czyli o 1:15 następnego dnia, ale wciąż w tej samej dobie rozkładowej. Typ `time` opisuje godzinę na zegarze, kończy się na `24:00:00` i nie przyjmie takiej wartości. Typ **`interval`** opisuje długość odcinka czasu, więc `25 godzin 15 minut` jest dla niego zwykłą wartością. W rozkładzie zapisujesz zatem, **ile czasu po początku doby** następuje odjazd, a konkretny moment otrzymujesz, dodając tę wartość do daty:

```sql
SELECT (DATE '2026-12-19' + INTERVAL '25 hours 15 minutes') AS kurs_nocny;
```

```text
     kurs_nocny
---------------------
 2026-12-20 01:15:00
(1 row)
```

**Zmiana czasu.** Dwa razy w roku doba nie ma 24 godzin: w marcu zegary skaczą o godzinę do przodu, a w październiku cofają się. Dodanie godziny do północy działa więc tylko w zwykłe dni. Gdy liczysz moment (`timestamptz`), a zegary są przestawiane, wynik przesuwa się o godzinę: północ 25 października 2026 r. w Warszawie plus `INTERVAL '08:00:00'` to 7:00, a 29 marca 2026 r. to 9:00. Specyfikacja GTFS liczy dlatego czas od „południa minus 12 godzin”, i taki punkt początkowy daje w obu dniach 8:00:

`(TIMESTAMPTZ '2026-10-25 12:00 Europe/Warsaw' - INTERVAL '12 hours') + INTERVAL '08:00'`

Ta sztuczka działa dlatego, że zegary przestawia się w nocy: w południe obowiązuje już nowy czas, więc godziny liczone od tak wyznaczonego punktu zgadzają się z zegarem przez całą resztę dnia. W zwykły dzień „południe minus 12 godzin” to po prostu północ.

## 4. `ENUM` vs tabela słownikowa / `text + CHECK`

Często kolumna może przyjmować tylko wartości z krótkiej listy, np. typ pojazdu. PostgreSQL ma do tego typ wyliczeniowy `CREATE TYPE ... AS ENUM ('autobus', 'tramwaj')`, który odrzuci każdą inną wartość. Kłopot polega na tym, że trudniej go zmieniać w migracjach (skryptach zmieniających schemat działającej bazy): wartość można dodać (`ALTER TYPE ... ADD VALUE`) i zmienić jej nazwę, natomiast **usunąć się jej nie da** (`dropping an enum value is not implemented`). Trzeba utworzyć nowy typ i przepisać kolumnę. Dla list, które mogą się zmieniać (typy pojazdów, statusy komunikatów, rodzaje biletów), wygodniejsze są:
- **`text NOT NULL CHECK (typ IN ('autobus', 'tramwaj'))`** — gdy lista ma kilka prostych wartości,
- **osobna tabela słownikowa** z `FOREIGN KEY` — gdy wartości mają też własne pola (np. opis, ikonę, kolor na tablicy LED).

Tabela słownikowa ma jeszcze jedną zaletę: nową wartość dodaje zwykły `INSERT`, bez zmiany schematu, więc może to zrobić panel administracyjny. `CHECK` wymaga migracji, ale regułę widać od razu w definicji tabeli i odczyt nie potrzebuje złączenia.

## Ćwiczenia

1. Który typ wybierzesz dla każdej z tych kolumn: (a) cena biletu 20-minutowego, (b) moment odebrania ramki GPS, (c) czas odjazdu kursu nocnego o 24:40, (d) kod przystanku max 16 znaków?
2. Sprawdź w `psql`, co się stanie przy `SELECT TIME '25:15:00';` vs `SELECT INTERVAL '25:15:00';`.

<details><summary>Odpowiedź</summary>

1. (a) `numeric(10, 2)`, (b) `timestamptz`, (c) `interval`, (d) `text CHECK (char_length(kod) <= 16)`.
2. `TIME '25:15:00'` zwróci błąd `date/time field value out of range: "25:15:00"`, natomiast `INTERVAL '25:15:00'` poprawnie zwróci `25:15:00`.

</details>

## Ściągawka

| Zastosowanie | Zalecany typ | Czego unikać |
|---|---|---|
| ID / liczniki | `bigint` / `integer` / `smallint` | `numeric` do ID |
| Kwoty / ceny biletów | `numeric(10, 2)` | `float` / `double precision` |
| Tekst | `text` (+ `CHECK`) | Zgadywane `varchar(50)` |
| Moment w czasie (GPS, audyt) | `timestamptz` | `timestamp` bez strefy |
| Czas w rozkładzie (>24h) | `interval` | `time` |
| Zmienny słownik | Tabela słownikowa / `text + CHECK` | Sztywny `ENUM` |

## Podsumowanie

1. Używaj `numeric` do pieniędzy i `timestamptz` do momentów na osi czasu.
2. W rozkładach jazdy (GTFS / SIP) godziny po północy zapisuj jako `interval`, a przy przeliczaniu na moment uwzględnij zmianę czasu.
3. `text` + `CHECK` jest w PostgreSQL równie szybki jak `varchar(n)` i pozwala opisać więcej niż samą długość.

<!-- nawigacja -->

---

**Poprzedni moduł:** [1. Start z PostgreSQL i architektura logiczna](01-start-podman-psql.md) · **Następny moduł:** [3. Więzy integralności (Constraints)](03-wiezy-integralnosci.md) · [Spis treści](../README.md#część-1-fundamenty-i-sql)
