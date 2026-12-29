---
id: "4"
title: "Klucze główne: naturalne, syntetyczne i złożone"
difficulty: "intermediate"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/03-denormalizacja.md"
---

# 4. Klucze główne: naturalne, syntetyczne i złożone

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [3. Świadoma denormalizacja i kiedy łamać 3NF](03-denormalizacja.md)
- **Cele nauki:**
  1. Wybierać typ klucza głównego: **`bigint GENERATED ALWAYS AS IDENTITY`** vs **`uuid` (`UUIDv7` vs `UUIDv4`)** vs **klucz złożony**.
  2. Zrozumieć wpływ losowego `UUIDv4` na fragmentację stron indeksu B-Tree i pamięci `shared_buffers`.
  3. Stosować wzorzec: wewnętrzny `bigint PK` do `JOIN`-ów + zewnętrzny klucz biznesowy (`UNIQUE`) lub `UUIDv7` dla publicznych URL-i API.

---

Wybór klucza głównego (`PRIMARY KEY`) jest jedną z najtrudniejszych do późniejszego odkręcenia decyzji w bazie danych, ponieważ ten sam typ powielasz we wszystkich kluczach obcych (`FOREIGN KEY`) i indeksach tabel zależnych. Różnice między podejściami wynikają z rozmiaru klucza i z tego, w którym miejscu indeksu B-Tree trafiają nowe wiersze.

Żeby to zrozumieć, wystarczy prosty obraz. **Indeks B-Tree** (domyślny typ indeksu, zakładany m.in. dla każdego klucza głównego) to uporządkowane drzewo podzielone na **strony** po 8 kB. Na dole leżą liście z posortowanymi wartościami, wyżej strony mówiące, do którego liścia zejść. Gdy nowa wartość nie mieści się w swoim liściu, strona **dzieli się** na dwie (*page split*). Baza trzyma ostatnio używane strony w pamięci, w buforze `shared_buffers`; strona, której tam nie ma, musi zostać wczytana z dysku.

Skutki widać z opóźnieniem. Z małą tabelą każdy wybór działa tak samo dobrze. Dopiero przy milionach wierszy indeks przestaje mieścić się w pamięci, zapisy zwalniają albo sekwencja dochodzi do końca zakresu, a zmiana typu klucza razem ze wszystkimi kluczami obcymi oznacza poważną operację na działającej bazie. Porównasz trzy rodzaje kluczy syntetycznych na konkretnych rozmiarach indeksów, a potem rozstrzygniesz, kiedy lepszy jest klucz naturalny albo złożony i jak połączyć tanie złączenia wewnątrz bazy z bezpiecznym identyfikatorem w API.

## 1. Jak to działa: `bigint IDENTITY` vs `UUIDv4` vs `UUIDv7`

**Klucz syntetyczny** (*surrogate key*) nie ma znaczenia w domenie, służy tylko do identyfikacji. Trzy popularne rodzaje:

1. **`bigint GENERATED ALWAYS AS IDENTITY` (8 bajtów, standard SQL zastępujący stary `bigserial`):**
   - Nowe wiersze dostają rosnące numery (`1, 2, 3...`), więc każdy nowy wpis w indeksie `B-Tree` ląduje **na samym prawym końcu drzewa** (*right-leaning append*). W pamięci RAM (`shared_buffers`) gorąca jest tylko ostatnia strona indeksu, strony wypełniają się prawie w całości (domyślnie do 90%), a porównanie 8-bajtowych liczb przy `JOIN` jest tanie.
   - Dlaczego `GENERATED ALWAYS AS IDENTITY`, a nie stary `bigserial`? `IDENTITY` blokuje przypadkowe ręczne wpisanie numeru z kodu aplikacji bez jawnego `OVERRIDING SYSTEM VALUE`, więc trudniej o wiersz z numerem, którego sekwencja jeszcze nie wydała. Samo ograniczenie nie załatwia jednak importu: po `INSERT ... OVERRIDING SYSTEM VALUE` albo `COPY` z podanym `id` sekwencja stoi w miejscu i trzeba ją przesunąć przez `setval`, inaczej kolejny `INSERT` trafi na zajęty numer.
2. **Losowe `UUIDv4` (`gen_random_uuid()`, 16 bajtów):**
   - Jest dwukrotnie szersze w każdym indeksie i kluczu obcym (`16 B` vs `8 B`), ale główny problem przy milionach wierszy jest inny: **całkowita losowość**. Każdy kolejny `INSERT` trafia w losowy liść drzewa B-Tree. Powoduje to częste podziały stron (*page splits*), słabsze wypełnienie stron i większy indeks, a gdy indeks nie mieści się w `shared_buffers`, także odczyty z dysku przy zapisie.
3. **Uporządkowane czasowo `UUIDv7` (`16 B`, prefiks ze znacznikiem czasu Unix ms + losowy ogon):**
   - Łączy obie zalety: można je generować po stronie klienta / usługi Go przed zapisem do bazy i wystawiać w publicznym API bez zdradzania liczby rekordów (`1, 2, 3...`), a ponieważ zaczyna się od rosnącego czasu, dopisuje się **sekwencyjnie na prawym końcu drzewa B-Tree** podobnie jak `bigint`. Ceną jest ujawnienie czasu: z `UUIDv7` każdy odczyta, kiedy rekord powstał. (W Go generujesz je np. przez `google/uuid` `uuid.NewV7()`, a w PostgreSQL 18 jest już wbudowane `uuidv7()`).

**Ile to kosztuje w praktyce.** Trzy tabele po 2 miliony wierszy, każda z jedną kolumną klucza, na PostgreSQL 17 (UUID o układzie `v7` złożony w SQL, bo wersja 17 nie ma funkcji `uuidv7()`):

| Klucz | Rozmiar indeksu klucza głównego | Średnie wypełnienie liści |
|---|---|---|
| `bigint` | 43 MB | 90% |
| `UUIDv4` | 76 MB | 71% |
| `UUIDv7` | 60 MB | 90% |

Między `v7` a `bigint` różnica bierze się z samej szerokości klucza. `v4` jest większy od `v7`, mimo że ma tyle samo bajtów, bo podziały stron zostawiają w nich wolne miejsce. Liczby zależą od liczby wierszy, ale proporcje są typowe. Rozmiar sprawdzisz przez `pg_relation_size`, a wypełnienie funkcją `pgstatindex` z rozszerzenia `pgstattuple`.

## 2. Klucze naturalne i klucze złożone — kiedy są niezastąpione?

**Klucz naturalny** to przeciwieństwo syntetycznego: wartość, która istnieje w domenie niezależnie od bazy, jak kod przystanku, numer rejestracyjny czy NIP. **Klucz złożony** składa się z kilku kolumn. Pytanie nie brzmi „który jest lepszy”, tylko co ma identyfikować wiersz przez całe jego życie, bo na tym będą polegać inne tabele.

- **Dlaczego klucz naturalny (np. `kod_przystanku = 'CENTR-01'` lub `numer_linii = '175'`) rzadko powinien być `PRIMARY KEY`?**
  Bo kody uważane za stałe zmieniają się po reformie układu komunikacyjnego, fuzji gmin albo korekcie literówki. Gdy `id bigint` jest kluczem głównym, a `kod text NOT NULL UNIQUE` ma osobne ograniczenie unikalności, zmiana kodu przystanku to `UPDATE` jednego wiersza w `sip.przystanki`. Gdyby kluczem był kod, `ON UPDATE CASCADE` musiałby przepisać wszystkie wiersze tabel zależnych. *(Wyjątkiem są małe, stabilne słowniki ISO, np. kody walut `'PLN'`, `'EUR'`).*
- **Kiedy klucz złożony (`PRIMARY KEY (kurs_id, kolejnosc)`) wygrywa ze sztucznym `id`?**
  W tabelach łączących i ściśle podrzędnych pozycjach (`sip.wariant_przystanki`, `sip.czasy_przystankow`, `sip.wyjatki_kalendarza`). Sztuczne `id bigint` w tabeli `czasy_przystankow` z kilkudziesięcioma milionami wierszy oznaczałoby dodatkowe 8 bajtów w każdym wierszu i jeszcze jeden indeks, bo indeks `UNIQUE (kurs_id, kolejnosc)` i tak jest potrzebny. Złożony `PRIMARY KEY (kurs_id, kolejnosc)` załatwia identyfikację, niezmiennik unikalności i indeks do pobierania przystanków kursu. Wadą jest dłuższe odwołanie: każda tabela wskazująca na taki wiersz musi powtórzyć obie kolumny, a zmiana `kolejnosc` zmienia jego tożsamość.

```sql
-- Wzorzec łączący szybkość wewnętrznego bigint z bezpiecznym publicznym UUIDv7 w API:
CREATE TABLE sip.pojazdy (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id   uuid NOT NULL UNIQUE,          -- generowane jako UUIDv7 dla zewnętrznych URL-i
    nr_taborowy text NOT NULL UNIQUE,          -- zmienialny klucz biznesowy (UNIQUE, nie PK!)
    pojemnosc   smallint NOT NULL CHECK (pojemnosc > 0)
);
```

Każdy z trzech identyfikatorów w tej tabeli ma jedno zadanie. Po `id` idą klucze obce i złączenia, bo jest najwęższy i rośnie po kolei. `public_id` trafia do adresów API: nie da się z niego odgadnąć następnego ani policzyć pojazdów. `nr_taborowy` to wartość, którą widzą ludzie i którą wolno zmienić, więc nic na nią nie wskazuje. Ceną są dwa dodatkowe indeksy, które baza zakłada dla ograniczeń `UNIQUE`.

> **Pułapka (`int` / `integer` zamiast `bigint` na PK):** czterobajtowy `integer` kończy się na ok. **2,14 miliarda** (`2 147 483 647`). Tabela słownikowa nigdy się do tego nie zbliży, ale w tabeli pozycji GPS pojazdów, logów kasowników lub zdarzeń `outbox` (gdzie nawet wycofane transakcje i upserty podbijają sekwencję) limit da się wyczerpać. Od tej chwili każdy `INSERT` kończy się błędem, a zmiana typu na `bigint` przepisuje całą tabelę pod blokadą. **Na syntetyczne klucze główne od początku używaj `bigint`.**

## Ćwiczenia

1. **Dobór klucza do 3 tabel:** dobierz `PRIMARY KEY` (wraz z uzasadnieniem) dla: (a) tabeli `sip.czasy_przystankow` (50 mln wierszy wiążących `kurs_id` z `kolejnosc`), (b) tabeli `sip.bilety_qr` generowanych offline w kasowniku pojazdu podczas utraty zasięgu GSM, (c) tabeli `sip.linie`.
2. **Naprawa starego `serial`:** dlaczego w nowym kodzie PostgreSQL 17 piszemy `id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY` zamiast `id bigserial PRIMARY KEY`?

<details><summary>Rozwiązania referencyjne</summary>

1. (a) **Klucz złożony `PRIMARY KEY (kurs_id, kolejnosc)`** — brak zbędnej kolumny `id` i podwójnego indeksu na 50 mln wierszy; zapytania `WHERE kurs_id = $1 ORDER BY kolejnosc` korzystają z tego jednego indeksu.
   (b) **`uuid` w wersji `UUIDv7`** — kasownik bez łączności z serwerem może wygenerować unikalny identyfikator biletu bez uzgadniania z serwerem, a po synchronizacji wsadowej indeks B-Tree w bazie nie fragmentuje się tak jak przy `UUIDv4`. Identyfikator nie jest zabezpieczeniem: autentyczność biletu musi potwierdzać podpis.
   (c) **`bigint GENERATED ALWAYS AS IDENTITY`** + `numer text NOT NULL UNIQUE`.
2. `bigserial` to niestandardowy skrót, który tworzy sekwencję i ustawia `DEFAULT nextval(...)`. Nie broni przed ręcznym podaniem `id` w `INSERT` (co prowadzi później do `duplicate key value violates unique constraint` przy kolejnym automatycznym `INSERT`). Standardowe `GENERATED ALWAYS AS IDENTITY` odrzuca ręcznie podane `id`, a sekwencja należy do kolumny, więc nie wymaga osobnego `GRANT USAGE ON SEQUENCE`.

</details>

## Ściągawka

| Rodzaj klucza | Rozmiar | Lokalność B-Tree | Kiedy wybierać |
|---|---|---|---|
| `bigint GENERATED ALWAYS AS IDENTITY` | `8 B` | Bardzo dobra (sekwencyjna) | Domyślny wybór dla wewnętrznych encji i szybkich `JOIN`-ów |
| `uuid` (**`UUIDv7`**) | `16 B` | Bardzo dobra (czasowa) | Generowanie ID po stronie klienta/offline, publiczne identyfikatory API |
| `uuid` (**`UUIDv4`**) | `16 B` | Słaba (losowe skoki stron) | Tylko małe/średnie tabele lub tokeny, gdzie czas utworzenia musi być ukryty |
| Klucz złożony `(rodzic_id, nr)` | Suma kolumn | Dobra w obrębie rodzica | Tabele łączące `N:M` i uporządkowane pozycje dziecka (`stop_times`) |
| Kod biznesowy (`'CENTR-01'`) | Zmienny | Zależna od tekstu | Jako **`UNIQUE`**, prawie nigdy jako główny `PK` powielany w FK |

## Podsumowanie

1. Używaj `bigint GENERATED ALWAYS AS IDENTITY` jako domyślnego wewnętrznego klucza głównego, a unikalności kodów biznesowych pilnuj ograniczeniem `UNIQUE`.
2. Jeśli potrzebujesz identyfikatora `UUID` jako klucza głównego dużej tabeli, wybieraj uporządkowany czasowo **`UUIDv7`** zamiast losowego `UUIDv4`.
3. W dużych tabelach łączących i pozycyjnych stosuj naturalny klucz złożony `PRIMARY KEY (rodzic_id, kolejnosc)` zamiast dokładać zbędną kolumnę `id`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [3. Świadoma denormalizacja i kiedy łamać 3NF](03-denormalizacja.md) · **Następny moduł:** [5. Hierarchie, drzewa i kolejność elementów](05-hierarchie-kolejnosc.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
