---
id: "0"
title: "SQL od absolutnego zera"
difficulty: "beginner"
section: "01-podstawy"
---

# 0. SQL od absolutnego zera

## Informacje o module

- **Poziom trudności:** beginner (bez wcześniejszej znajomości SQL)
- **Cele nauki:**
  1. Zrozumieć, czym jest **tabela**, **wiersz**, **kolumna**, **klucz główny (`PRIMARY KEY`)** i **relacja (`FOREIGN KEY`)**.
  2. Umieć napisać pierwsze zapytania: `SELECT`, `FROM`, `WHERE`, `AND`/`OR`, `ORDER BY`, `LIMIT`.
  3. Rozumieć różnicę między podejściem *imperatywnym* (pętla `for` w Go) a *deklaratywnym* (mówisz bazie **co** chcesz, a nie **jak** ma to znaleźć).
  4. Umieć samodzielnie dodać (`INSERT`), zmienić (`UPDATE`) i usunąć (`DELETE`) wiersz — bez zepsucia całej tabeli.

---

Prawie każda aplikacja musi coś trwale zapamiętać: użytkowników, zamówienia, a w naszym przypadku linie autobusowe i przystanki. Można to trzymać w plikach, ale wtedy to na tobie spoczywa dbanie o to, żeby dwa jednoczesne zapisy nie zniszczyły danych, żeby awaria w połowie zapisu nie zostawiła pliku w połowie i żeby wyszukanie jednego rekordu wśród milionów nie wymagało czytania wszystkiego. Te problemy rozwiązuje **baza danych**, a PostgreSQL jest jedną z nich. Jest **serwerem**: działa jako osobny proces, a twoja aplikacja łączy się z nim przez sieć i wysyła mu polecenia w języku **SQL**.

Ten moduł uczy tylko języka. Przykłady możesz najpierw przeczytać, ale więcej zapamiętasz, jeśli będziesz je uruchamiać. Jak postawić serwer i wczytać dane, pokazuje [następny moduł](01-start-podman-psql.md), w punkcie 2.

Nawet gdy aplikacja korzysta z biblioteki, która sama buduje zapytania (ORM), SQL nie znika. Trafisz na niego w logach, w komunikatach błędów i wtedy, gdy trzeba sprawdzić w bazie, co się naprawdę zapisało. Bez jego znajomości zostają domysły: lista w aplikacji jest pusta i nie wiadomo, czy brakuje danych, czy warunek odrzucił wiersze. Zaczniesz od tabel i kluczy, potem napiszesz zapytania wybierające i sortujące, poznasz `NULL`, który zachowuje się inaczej niż `nil` w kodzie, a na końcu nauczysz się dodawać, zmieniać i usuwać wiersze tak, żeby nie stracić przy tym całej tabeli.

## 1. Jak to działa: tabela jak arkusz Excela, ale ze ścisłymi zasadami

PostgreSQL należy do **relacyjnych** baz danych. Dane leżą w **tabelach**, a każda tabela opisuje jeden rodzaj rzeczy: jedna linie, inna przystanki, jeszcze inna wykonane kursy. Tabela przypomina arkusz kalkulacyjny, z tą różnicą, że baza pilnuje typów i reguł zapisanych w definicji tabeli. W arkuszu w kolumnie z liczbami można wpisać „brak” albo „ok. 5”. Baza takiego zapisu nie przyjmie.

Cztery pojęcia, które będą wracać w całym tutorialu:

- **Kolumny** opisują cechy (np. `id`, `numer`, `typ`, `aktywna`). Każda kolumna ma **jeden typ danych** (np. liczba, tekst, prawda/fałsz).
- **Wiersze** to konkretne rekordy (jedna linia autobusowa = jeden wiersz).
- **`PRIMARY KEY` (`id`)** (klucz główny) jednoznacznie identyfikuje wiersz: nie może się powtórzyć ani być pusty. Dwa przystanki mogą mieć tę samą nazwę, ale ich `id` są różne.
- **`FOREIGN KEY` (`linia_id`)** (klucz obcy) wskazuje `id` w innej tabeli. Zamiast przepisywać numer i typ linii w każdym kursie, zapisujesz `linia_id = 1`, a baza nie przyjmie wartości, której nie ma w tabeli linii.

Po co rozdzielać dane na kilka tabel i łączyć je przez `id`? Wyobraź sobie, że w każdym wykonanym kursie zapisujesz numer i typ linii słowami. Gdy linia zmieni numer, trzeba poprawić tysiące wierszy, a każdy pominięty będzie od tej chwili kłamał. Przy kluczu obcym numer jest zapisany w jednym miejscu, więc poprawiasz jeden wiersz. Stąd słowo „relacyjna”: dane są powiązane, a nie kopiowane.

W tym tutorialu pracujemy na małej bazie **Systemu Informacji Pasażerskiej (SIP)**, czyli systemu, który wie, jakie linie i przystanki istnieją, i pokazuje pasażerom odjazdy. Wszystkie tabele i dane startowe znajdziesz w pliku [`sql/00-seed-sip.sql`](sql/00-seed-sip.sql). Słowo *seed* oznacza właśnie dane startowe, które „zasiewa się” w pustej bazie.

W przykładach przed nazwą tabeli stoi `sip.`, np. `sip.linie`. `sip` to **schemat**, czyli nazwana grupa tabel wewnątrz bazy, podobna do pakietu w kodzie. Czytaj `sip.linie` jako „tabela `linie` ze schematu `sip`”.

Tak wygląda tabela `sip.linie`:

| id | numer | typ | aktywna |
| :-: | :---: | :---: | :---: |
| 1 | `175` | `autobus` | `true` |
| 2 | `504` | `autobus` | `true` |
| 3 | `9` | `tramwaj` | `true` |
| 4 | `N32` | `autobus` | `false` |

A tak tabela `sip.przystanki`:

| id | kod | nazwa | dzielnica | na_zadanie |
| :-: | :---: | :---: | :---: | :---: |
| 1 | `CENTR-01` | Dworzec Centralny | Śródmieście | `false` |
| 2 | `RONDO-01` | Rondo ONZ | Wola | `false` |
| 3 | `OCHOT-01` | Plac Narutowicza | Ochota | `false` |
| 4 | `MOKOT-01` | Rondo Unii | Mokotów | `false` |
| 5 | `LOTN-01` | Lotnisko Chopina | *`NULL`* | `false` |
| 6 | `ZAEJ-01` | Zajezdnia Południe | Mokotów | `true` |

Zwróć uwagę na dwie rzeczy. Numer linii ma typ tekstowy, bo `N32` nie jest liczbą. A lotnisko nie ma dzielnicy: w tym miejscu stoi `NULL`, czyli „brak wartości”, do którego wrócimy w punkcie 4.

## 2. Pierwsze zapytanie: `SELECT`, `FROM`, `WHERE`

Załóżmy, że chcesz dostać listę linii, które jeżdżą. W Go taki wybór to pętla `for _, l := range linie { if l.Aktywna { ... } }`. Piszesz w niej, **jak** znaleźć dane: przejdź po kolei po wszystkich elementach, sprawdź warunek, dodaj do wyniku.

Zapytanie w **SQL** jest **deklaratywne**: podajesz, **jakie kolumny** i **z jakiej tabeli** chcesz zobaczyć oraz **jaki warunek** mają spełniać wiersze, czyli opisujesz **co** chcesz dostać. Kolejność przeglądania danych i użycie indeksów dobiera baza. (Indeks to dodatkowa struktura, która pozwala znaleźć wiersz bez czytania całej tabeli, podobnie jak skorowidz w książce.) Dzięki temu to samo zapytanie działa na czterech wierszach i na czterech milionach, a gdy dodasz indeks, przyspieszy bez zmiany w kodzie.

Zacznijmy od najkrótszej postaci. Gwiazdka (`*`) oznacza „wszystkie kolumny”, a `FROM` mówi, skąd je wziąć. Średnik kończy polecenie:

```sql
SELECT * FROM sip.linie;
```

Zwykle nie potrzebujesz wszystkiego. Po `SELECT` wymieniasz wtedy kolumny, a w `WHERE` zapisujesz warunek, który baza sprawdza dla każdego wiersza. Do wyniku trafiają tylko te, dla których jest prawdziwy:

```sql
SELECT numer, typ
FROM sip.linie
WHERE aktywna = true;
```

Wynik:

| numer | typ |
| :---: | :---: |
| `175` | `autobus` |
| `504` | `autobus` |
| `9` | `tramwaj` |

Linia `N32` zniknęła z wyniku, bo ma `aktywna = false`. Kolumny `aktywna` też nie widać: można filtrować po kolumnie, której się nie wyświetla.

W kodzie aplikacji lepiej wymieniać kolumny niż pisać `*`. Zapytanie nie pobiera wtedy zbędnych danych i nie zmienia wyniku, gdy ktoś doda do tabeli nową kolumnę. Kod, który oczekuje określonej liczby kolumn (np. `rows.Scan` w Go), przy `*` przestałby wtedy działać.

> **Pułapka:** w SQL tekst zapisujesz w **pojedynczych apostrofach** (`'autobus'`). Podwójne cudzysłowy `"nazwa"` oznaczają w SQL *nazwę kolumny lub tabeli*, więc `WHERE typ = "autobus"` kończy się błędem `column "autobus" does not exist`. Baza szukała kolumny o nazwie `autobus`.

## 3. Łączenie warunków (`AND`, `OR`, `IN`) oraz sortowanie (`ORDER BY`, `LIMIT`)

Jeden warunek rzadko wystarcza. Operator `AND` wymaga, żeby oba warunki były prawdziwe, a `OR` — żeby prawdziwy był przynajmniej jeden. Osobnym elementem jest kolejność wyniku: tabela w bazie **nie ma ustalonej kolejności wierszy**. Jeśli o nią nie poprosisz, baza zwraca wiersze tak, jak jej w danej chwili wygodniej, i po kilku zmianach danych kolejność może być inna. O kolejności decyduje dopiero `ORDER BY`.

Pokaż tylko aktywne autobusy i posortuj je rosnąco według numeru. `ASC` (*ascending*) to kolejność rosnąca i jest domyślna, a `DESC` to malejąca:

```sql
SELECT numer, typ
FROM sip.linie
WHERE aktywna = true
  AND typ = 'autobus'
ORDER BY numer ASC;
```

| numer | typ |
| :---: | :---: |
| `175` | `autobus` |
| `504` | `autobus` |

Podział na linie jest dowolny: baza czyta całość aż do średnika, a łamanie wierszy służy tylko czytelnikowi.

`numer` jest tekstem, więc sortuje się go znak po znaku, jak słowa w słowniku. Cztery linie z tabeli ułożą się jako `175`, `504`, `9`, `N32`: tramwaj `9` trafia za `504`, bo znak `9` jest dalej niż `5`. To częsta niespodzianka przy numerach, kodach i wersjach zapisanych jako tekst.

> **Pułapka:** gdy łączysz `AND` i `OR` w jednym `WHERE`, **dodaj nawiasy**. `AND` wiąże silniej niż `OR` (tak jak mnożenie przed dodawaniem), więc `WHERE a OR b AND c` znaczy `a OR (b AND c)`, a nie `(a OR b) AND c`. Baza nie zgłosi błędu, tylko zwróci inne wiersze, niż się spodziewasz.

Dwie przydatne konstrukcje:

- **`IN (...)`** — krótszy zapis dla „jedna z kilku wartości”: `WHERE dzielnica IN ('Wola', 'Ochota')` znaczy to samo co dwa porównania połączone `OR`.
- **`LIMIT 2`** — zwróć najwyżej 2 wiersze (np. „2 najbardziej opóźnione kursy”). Używaj go razem z `ORDER BY`: bez sortowania baza może zwrócić dowolne dwa wiersze, za każdym razem inne.

## 4. Najprostsze sprawdzanie `NULL`

W tabeli `przystanki` Lotnisko Chopina ma `dzielnica = NULL`. **`NULL` oznacza „brak wartości / nieznana wartość”** — to nie jest pusty tekst `''` ani zero `0`. Pusty tekst mówiłby „wiemy, że nazwa dzielnicy jest pusta”, a `NULL` mówi „nie wiemy albo to pytanie nie ma tu sensu”. Do szukania takich wierszy służy osobny operator `IS NULL`:

```sql
SELECT kod, nazwa
FROM sip.przystanki
WHERE dzielnica IS NULL;
```

| kod | nazwa |
| :---: | :---: |
| `LOTN-01` | Lotnisko Chopina |

Dlaczego nie można napisać po prostu `= NULL`? Jeśli nie znasz wartości, nie umiesz powiedzieć, czy jest równa czemukolwiek, nawet drugiej nieznanej. Dlatego w SQL warunek może mieć trzy wyniki: prawda, fałsz albo **nieznane** (też zapisywane jako `NULL`). `WHERE` przepuszcza tylko prawdę.

> **Pułapka:** `WHERE dzielnica = NULL` **nie zwróci żadnego wiersza**, i to bez komunikatu o błędzie. Porównanie z nieznaną wartością daje wynik nieznany, a `WHERE` takie wiersze odrzuca. Do sprawdzania braku wartości służą `IS NULL` i `IS NOT NULL`. Z tego samego powodu `WHERE dzielnica <> 'Wola'` (operator `<>` znaczy „różne od”) pominie Lotnisko Chopina: zwróci 4 przystanki, choć poza Wolą jest ich 5.

## 5. Dodawanie, zmiana i usuwanie wierszy (`INSERT`, `UPDATE`, `DELETE`)

`SELECT` tylko czyta. Dane zmieniają trzy inne polecenia: `INSERT` dodaje wiersze, `UPDATE` zmienia istniejące, a `DELETE` je usuwa.

Przy dodawaniu wymieniasz kolumny, a w `VALUES` wartości w tej samej kolejności. Kolumny `id` tu nie ma: nasza tabela każe bazie nadawać ją samej (w definicji stoi `GENERATED ALWAYS AS IDENTITY`), więc próba wpisania własnej wartości zakończyłaby się błędem.

```sql
INSERT INTO sip.przystanki (kod, nazwa, dzielnica, na_zadanie)
VALUES ('BIEL-01', 'Metro Młociny', 'Bielany', false);
```

Baza odpowiada `INSERT 0 1`: ostatnia liczba to liczba dodanych wierszy (zero przed nią to zaszłość, którą możesz ignorować).

`UPDATE` po `SET` podaje nowe wartości, a `WHERE` wskazuje, których wierszy dotyczą. Odpowiedź `UPDATE 1` mówi, że zmienił się jeden wiersz:

```sql
UPDATE sip.przystanki
SET na_zadanie = true
WHERE kod = 'BIEL-01';
```

`DELETE` usuwa całe wiersze, więc nie wymienia się w nim kolumn:

```sql
DELETE FROM sip.przystanki
WHERE kod = 'BIEL-01';
```

Reguły z definicji tabel działają przy każdej zmianie. Próba usunięcia linii `175` się nie powiedzie, bo odwołują się do niej warianty tras i kursy (`violates foreign key constraint`). Tak samo odrzuci kurs z `linia_id = 99`, bo takiej linii nie ma. Przystanek `BIEL-01` dało się usunąć, ponieważ nic jeszcze na niego nie wskazywało.

> **Pułapka:** `UPDATE` lub `DELETE` **bez klauzuli `WHERE`** zmienia albo **usuwa wszystkie wiersze tabeli**. Baza nie pyta o potwierdzenie. Przy ręcznych operacjach najpierw sprawdź warunek zapytaniem `SELECT ... WHERE ...`, a samą zmianę wykonaj w transakcji: po `BEGIN` sprawdź liczbę zmienionych wierszy (`UPDATE 1`) i dopiero wtedy wydaj `COMMIT`, a w razie pomyłki `ROLLBACK`.

**Transakcja**, o której mowa w ostatniej ramce, to grupa poleceń zatwierdzana w całości albo wcale. Do chwili `COMMIT` inni nie widzą twoich zmian, a `ROLLBACK` je porzuca. Bez `BEGIN` każde polecenie zatwierdza się od razu i nie ma czego cofać. Transakcjom poświęcony jest osobny moduł w części 4.

## Ćwiczenia

Korzystając z tabel `sip.linie`, `sip.przystanki` i `sip.wykonane_kursy` z pliku `sql/00-seed-sip.sql`. Tabela `wykonane_kursy` opisuje przejazdy: `pojazd_nr` to numer pojazdu, a `opoznienie_sec` opóźnienie w sekundach (wartość ujemna oznacza kurs przed czasem, a `NULL` brak pomiaru).

1. Wypisz `kod` i `nazwa` wszystkich przystanków w dzielnicy `'Mokotów'`.
2. Wypisz wszystkie przystanki, które **nie mają** podanej dzielnicy (`NULL`) **lub** są przystankami na żądanie.
3. Wypisz 2 najbardziej opóźnione kursy z tabeli `sip.wykonane_kursy` (kolumny `pojazd_nr`, `opoznienie_sec`), pomijając kursy bez pomiaru (`NULL`).
4. Napisz zapytanie `UPDATE`, które aktywuje linię `'N32'`.

<details><summary>Rozwiązania referencyjne</summary>

1.
   ```sql
   SELECT kod, nazwa
   FROM sip.przystanki
   WHERE dzielnica = 'Mokotów';
   ```
   Wynik: `MOKOT-01` (Rondo Unii), `ZAEJ-01` (Zajezdnia Południe).

2.
   ```sql
   SELECT kod, nazwa, dzielnica, na_zadanie
   FROM sip.przystanki
   WHERE dzielnica IS NULL OR na_zadanie = true;
   ```
   Wynik: `LOTN-01` (Lotnisko Chopina) oraz `ZAEJ-01` (Zajezdnia Południe).

3.
   ```sql
   SELECT pojazd_nr, opoznienie_sec
   FROM sip.wykonane_kursy
   WHERE opoznienie_sec IS NOT NULL
   ORDER BY opoznienie_sec DESC
   LIMIT 2;
   ```
   Wynik: `BUS-205 | 420`, `BUS-102 | 240`. Bez warunku `IS NOT NULL` pierwszy byłby kurs bez pomiaru: przy sortowaniu `DESC` PostgreSQL umieszcza `NULL` na początku (zmienia to `NULLS LAST`).

4.
   ```sql
   UPDATE sip.linie
   SET aktywna = true
   WHERE numer = 'N32';
   ```

</details>

## Ściągawka

| Polecenie | Co robi |
|---|---|
| `SELECT kol1, kol2 FROM tabela` | Wybiera kolumny z tabeli |
| `WHERE warunek` | Filtruje wiersze (`=`, `<>`, `>`, `<`, `AND`, `OR`, `IN`) |
| `IS NULL` / `IS NOT NULL` | Poprawne sprawdzanie braku wartości |
| `ORDER BY kol DESC` | Sortowanie malejące (domyślnie `ASC` — rosnące) |
| `LIMIT N` | Ograniczenie liczby zwróconych wierszy |
| `INSERT INTO ... VALUES (...)` | Dodanie nowego wiersza |
| `UPDATE ... SET ... WHERE ...` | Zmiana istniejących wierszy (bez `WHERE`: wszystkich) |
| `DELETE FROM ... WHERE ...` | Usunięcie wierszy (bez `WHERE`: wszystkich) |

## Podsumowanie

1. SQL jest językiem deklaratywnym: opisujesz **jaki wynik chcesz**, a sposób wyszukiwania dobiera baza.
2. Teksty zapisujesz w pojedynczych apostrofach `'...'`, a `NULL` sprawdzasz przez `IS NULL` / `IS NOT NULL`.
3. Przed każdym ręcznym `UPDATE` lub `DELETE` sprawdź swój warunek `WHERE` zapytaniem `SELECT`.

<!-- nawigacja -->

---

**Następny moduł:** [1. Start z PostgreSQL i architektura logiczna](01-start-podman-psql.md) · [Spis treści](../README.md#część-1-fundamenty-i-sql)
