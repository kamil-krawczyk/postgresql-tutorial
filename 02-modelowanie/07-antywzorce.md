---
id: "7"
title: "Antywzorce projektowe w relacyjnych bazach danych"
difficulty: "intermediate"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/06-polimorfizm-eav-jsonb.md"
---

# 7. Antywzorce projektowe w relacyjnych bazach danych

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [6. Polimorfizm, EAV i `JSONB`](06-polimorfizm-eav-jsonb.md)
- **Cele nauki:**
  1. Rozpoznawać podczas *code review* migracji SQL siedem antywzorców schematów relacyjnych.
  2. Rozumieć konkretne konsekwencje każdego antywzorca dla poprawności danych, unikalności i wydajności indeksów.
  3. Zastępować każdy antywzorzec odpowiednikiem w PostgreSQL 17.

---

Skróty w schemacie zwykle wyglądają rozsądnie w dniu, w którym powstają, a ich koszt widać dopiero przy większej ilości danych i kolejnych wymaganiach. Poniżej siedem takich skrótów: po czym je poznać, co psują i czym je zastąpić.

**Antywzorzec** to rozwiązanie, które wygląda na sensowną odpowiedź na problem, pojawia się w wielu projektach i regularnie kończy się kłopotami. Warto znać je z nazwy, bo najłatwiej zatrzymać je na **przeglądzie kodu** (*code review*) skryptu migracyjnego, zanim w nowej kolumnie pojawią się dane. **Migracja** to taki skrypt zmieniający schemat działającej bazy, np. dodający tabelę lub kolumnę.

Każdy z nich ktoś wprowadził z dobrego powodu: żeby nie pisać kolejnej migracji, nie zakładać następnej tabeli albo zdążyć na termin. Wycofanie takiej decyzji po roku oznacza jednak przepisywanie danych, które zdążyły się rozjechać. Dlatego przy każdym skrócie warto umieć powiedzieć konkretnie, jaka nieprawidłowość stanie się możliwa i jakie zapytanie ją pokaże, bo taki argument przekonuje w przeglądzie lepiej niż ogólne „tak się nie robi”.

## 1. Siedem klasycznych antywzorców i ich naprawa

### 1. *Jaywalking* — listy identyfikatorów po przecinku (`"1,3,5"`)
Pokusa jest zrozumiała: trzeba zapisać kilka identyfikatorów, a zakładanie dodatkowej tabeli wydaje się przesadą.

- **Objaw:** kolumna `przystanki_csv text` z wartością `'1,12,45'`.
- **Dlaczego boli:** brak `FOREIGN KEY`, brak typów liczbowych, zapytanie `LIKE '%1%'` dopasowuje `12` i `41`, zwykły indeks B-Tree nie pomaga, a usunięcie przystanku nr `12` wymaga edycji tekstu w każdym wierszu, który go zawiera.
- **Lekarstwo:** normalna tabela łącząca `wariant_przystanki` z kluczami obcymi.

### 2. Brak więzów `FOREIGN KEY` (*„aplikacja w Go tego dopilnuje”*)
Uzasadnienie zwykle brzmi: „sprawdzamy to w kodzie, a klucze obce spowalniają”.

- **Objaw:** nagie kolumny `linia_id bigint` bez `REFERENCES`.
- **Dlaczego boli:** aplikacja działa współbieżnie w wielu gorutynach i kontenerach. **`READ COMMITTED`** to domyślny **poziom izolacji** w PostgreSQL, czyli reguła mówiąca, jak bardzo transakcja jest odcięta od zmian innych: każde polecenie widzi to, co zatwierdzono przed jego rozpoczęciem (więcej w części 4). Gdy jedna transakcja na tym poziomie sprawdza `SELECT EXISTS(SELECT 1 FROM linie WHERE id = 5)` i szykuje `INSERT` wariantu, druga transakcja w tym samym czasie wykonuje `DELETE FROM linie WHERE id = 5` — obie przechodzą bez błędu i w bazie zostaje osierocony wariant. Dodatkowo skrypty migracyjne, ręczne poprawki SQL i nowe mikroserwisy omijają kod Go.
- **Lekarstwo:** deklaruj `FOREIGN KEY` oraz `CHECK` w bazie. Wstawiając wariant, baza sama blokuje wiersz linii przed usunięciem do końca transakcji. `DELETE` z drugiej transakcji poczeka więc na jej zakończenie, a potem dostanie błąd, bo linia ma już wariant. Przy odwrotnej kolejności błąd dostanie `INSERT`. Wyjątkiem bywają tabele z bardzo dużym strumieniem zapisów, np. `sip.pozycje_pojazdow` w naszym schemacie, w których z kluczy obcych rezygnuje się celowo.

### 3. Liczby, kwoty i daty trzymane jako `text` (oraz `float` dla pieniędzy!)
Zwykle zaczyna się od importu pliku CSV albo formularza: wartość przychodzi jako tekst, zapis „po prostu działa”, więc kolumna tekstowa zostaje.

- **Objaw:** `odjazd text` (`'2026-12-19 8:05'`), `cena text` (`'4,40 zł'`) lub `double precision` dla salda portmonetki pasażera.
- **Dlaczego boli:** w porządku tekstowym `'9:00' > '18:00'`, nic nie blokuje wpisania `'jutro'` albo `'31 lutego'`, a zmiennoprzecinkowe `0.1::float8 + 0.2::float8` daje błędy zaokrągleń binarnych IEEE-754.
- **Lekarstwo:** `timestamptz`, `date`, `interval` (dla godzin rozkładowych `> 24:00`), `numeric(10, 2)` (lub grosze w `bigint`) dla pieniędzy.

Właściwy typ to najtańsza walidacja, jaką możesz mieć: błędną wartość odrzuca baza, a sortowanie i porównania działają zgodnie ze znaczeniem danych, nie z kolejnością znaków.

### 4. *One True Lookup Table* (OTLT — jeden „uniwersalny” słownik na wszystko)
Jedna tabela zamiast dziesięciu wygląda na oszczędność: jeden ekran administracyjny, jedno repozytorium w kodzie.

- **Objaw:** tabela `slowniki(id PK, kategoria text, kod text, nazwa text)` mieszająca w jednym worku typy pojazdów, statusy biletów, dni tygodnia i strefy taryfowe.
- **Dlaczego boli:** jeśli kolumna `linie.typ_id` ma `REFERENCES slowniki(id)`, baza pozwoli wpisać jako typ tramwaju identyfikator wiersza `'Strefa Biletowa 2'` albo `'Status: Anulowany'`.
- **Lekarstwo:** osobna mała tabela dla każdego pojęcia (`typy_taboru`, `strefy_taryfowe`) albo `CHECK (typ IN ('autobus', 'tramwaj'))` dla bardzo krótkich, stabilnych zbiorów.

### 5. „Baza dokumentowa w jednej kolumnie `JSONB`”
Kusi przy prototypowaniu, gdy model jeszcze się zmienia i nie chce się pisać migracji.

- **Objaw:** tabela `kursy(id bigint PK, dane jsonb)` i cała struktura domenowa zapisana w `dane`.
- **Dlaczego boli:** rezygnujesz z `FOREIGN KEY`, `NOT NULL`, zwartego zapisu (w `JSONB` nazwy kluczy powtarzają się w każdym wierszu, a zmiana jednego pola przepisuje cały dokument) oraz czytelnych migracji.
- **Lekarstwo:** encje, klucze i pola filtrowane w kolumnach SQL; `JSONB` dla zmiennych dodatków (moduł 6).

### 6. Bezrefleksyjne `deleted_at` (*soft delete*) na każdej tabeli w systemie
Soft delete sam w sobie nie jest błędem (moduł 5 części 1). Antywzorcem jest dodawanie go wszędzie „na wszelki wypadek”.

- **Objaw:** każda z 40 tabel ma kolumnę `deleted_at timestamptz`.
- **Dlaczego boli:**
  1. **Psuje zwykłe `UNIQUE (kod)`:** po „miękkim usunięciu” przystanku `CENTR-01` nie możesz utworzyć nowego przystanku `CENTR-01` bez przebudowy unikalności na indeks częściowy `CREATE UNIQUE INDEX ... ON przystanki (kod) WHERE deleted_at IS NULL`.
  2. **`FOREIGN KEY` nie wie o `deleted_at`:** aktywny wariant trasy może nadal wskazywać na „usunięty” przystanek.
  3. **Ryzyko ujawnienia danych:** jedno zapytanie bez `AND deleted_at IS NULL` pokaże rekordy, które użytkownik uważa za usunięte. Warunek można schować w widoku, ale nic nie zmusza kodu, by z niego korzystał.
- **Lekarstwo:** dla danych podrzędnych i technicznych używaj `DELETE` (ewentualnie z zapisem śladu w `audit.zmiany`), a dla encji biznesowych wymagających wygaszania modeluj **jawny cykl życia domenowego**: `aktywna boolean` albo `status IN ('draft', 'active', 'retired')` i `okres_obowiazywania daterange`.

### 7. *God Table* — tabela na 140 kolumn pełnych `NULL`-i
Nazwa opisuje tabelę, która „wie wszystko” i której nikt nie odważy się ruszyć. Powstaje stopniowo: każde nowe wymaganie dokłada kolumnę do istniejącej tabeli, bo to najkrótsza migracja.

- **Objaw:** tabela `uzytkownicy_i_pracownicy` mająca wspólne kolumny dla pasażera, kierowcy autobusu, kontrolera biletów i dyspozytora (80% kolumn w każdym wierszu to `NULL`).
- **Dlaczego boli:** większości pól nie można oznaczyć jako `NOT NULL`, bo dla innych ról są puste, więc reguły „kierowca musi mieć numer prawa jazdy” baza nie pilnuje. Każda zmiana dotyczy tabeli, z której korzysta cały system.
- **Lekarstwo:** wspólna wąska tabela `konta` + dedykowane tabele ról (`kierowcy`, `kontrolerzy`), w których wymagane pola mogą mieć `NOT NULL`.

## Ćwiczenia

1. **Naprawa `UNIQUE` przy `deleted_at`:** w istniejącym systemie jest tabela `operatorzy(id bigint PK, nip text NOT NULL UNIQUE, deleted_at timestamptz)`, w której `deleted_at` musi zostać, ale po usunięciu błędnie założonego operatora nie da się ponownie zarejestrować tego samego numeru NIP. Napisz polecenia SQL, które to naprawią.
2. **Code review migracji:** programista proponuje kolumnę `godziny_odjazdow text` z zawartością `'08:00;08:15;08:30'` w tabeli `warianty_trasy`. Podaj trzy konkretne zapytania biznesowe SIP, które taki projekt utrudni lub zepsuje.

<details><summary>Rozwiązania referencyjne</summary>

1. Zdejmujemy globalne ograniczenie `UNIQUE` i zastępujemy je **częściowym indeksem unikalnym** obejmującym wyłącznie nieusunięte rekordy:
   ```sql
   -- poza transakcją: CONCURRENTLY nie działa między BEGIN a COMMIT
   CREATE UNIQUE INDEX CONCURRENTLY idx_operatorzy_nip_aktywni
       ON operatorzy (nip)
       WHERE deleted_at IS NULL;

   ALTER TABLE operatorzy DROP CONSTRAINT operatorzy_nip_key;
   ```

   Nowy indeks powstaje, zanim zniknie stare ograniczenie, więc unikalności cały czas coś pilnuje. `CONCURRENTLY` nie blokuje zapisów na czas budowy. Jeśli budowa się nie uda, zostaje indeks oznaczony jako `INVALID`: usuń go i spróbuj ponownie, a dopiero potem wykonaj `DROP CONSTRAINT`.
2. (a) „Pokaż 5 najbliższych odjazdów z przystanku `Plac Narutowicza` po godzinie `08:12`” (wymaga dzielenia tekstu i dodawania czasów przejazdu dla wszystkich wariantów, bez pomocy indeksu). (b) Przypisanie innego kalendarza (np. *kursuje tylko w dni szkolne*) lub rzeczywistego opóźnienia GPS do pojedynczego kursu z `08:15`. (c) Kursy nocne przechodzące po północy (`24:15`). Każdy kurs musi być osobnym wierszem w `kursy` / `czasy_przystankow`.

</details>

## Ściągawka

| Antywzorzec | Po czym poznać w migracji SQL | Właściwy wzorzec |
|---|---|---|
| *Jaywalking* | `tagi_csv text`, `przystanki_ids text` | Tabela łącząca z `FOREIGN KEY` |
| Brak więzów w bazie | Kolumny `*_id` bez `REFERENCES` | `REFERENCES`, `NOT NULL`, `CHECK` w DDL |
| Złe typy danych | `cena float8`, `data_urodzenia text` | `numeric`, `date`, `timestamptz`, `interval` |
| *OTLT* | Jedna tabela `slowniki(typ, kod, wartosc)` | Osobne słowniki domenowe lub `CHECK` |
| Wszystko w `JSONB` | Tabela z 2 kolumnami `(id, payload jsonb)` | Hybryda: rdzeń relacyjny + rozszerzenia `JSONB` |
| Ślepy *soft delete* | `deleted_at` na każdej tabeli + zwykłe `UNIQUE` | Jawny status domenowy + `audit.zmiany` (lub partial unique index) |

## Podsumowanie

1. Sama aplikacja na poziomie `READ COMMITTED` nie zastąpi więzów `FOREIGN KEY` i `UNIQUE` przy współbieżnych zapisach, bo między sprawdzeniem a zapisem inna transakcja może zmienić dane.
2. Dobieraj natywne typy PostgreSQL (`timestamptz`, `interval`, `numeric`, `daterange`) zamiast zapisywać je w `text` lub jednej kolumnie `JSONB`.
3. Traktuj *soft delete* jako wyjątek wymagający indeksów częściowych `WHERE deleted_at IS NULL`, a w domenie SIP preferuj jawne stany i okresy obowiązywania.

<!-- nawigacja -->

---

**Poprzedni moduł:** [6. Polimorfizm, EAV i `JSONB`](06-polimorfizm-eav-jsonb.md) · **Następny moduł:** [8. Czas, kalendarze i zakresy dat (`daterange`, `tstzrange`)](08-czas-kalendarze-zakresy.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
