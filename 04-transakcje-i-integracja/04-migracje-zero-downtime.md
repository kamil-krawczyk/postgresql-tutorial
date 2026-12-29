---
id: "4"
title: "Migracje schematu i bezpieczna ewolucja bazy"
difficulty: "advanced"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/03-listen-notify-outbox.md"
---

# 4. Migracje schematu i bezpieczna ewolucja bazy

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [3. Zdarzenia z bazy: `LISTEN`/`NOTIFY` i Outbox](03-listen-notify-outbox.md)
- **Cele nauki:**
  1. Unikać blokad **`ACCESS EXCLUSIVE`**, które zatrzymują **cały ruch odczytów i zapisów** na dużej tabeli.
  2. Dodawać bez przestoju indeksy (`CREATE INDEX CONCURRENTLY`), klucze obce i `CHECK` (`NOT VALID` → `VALIDATE CONSTRAINT`) oraz `NOT NULL` z `lock_timeout`.
  3. Przeprowadzać niekompatybilne zmiany schematu (np. zmianę nazwy/typu kolumny) bez przestoju według wzorca **Expand & Contract**.

---

**Migracja** to plik z SQL-em, który zmienia schemat bazy, np. dodaje kolumnę. Migracje mają numery, leżą w repozytorium obok kodu, a narzędzie takie jak `goose` pamięta, które już wykonało, i uruchamia brakujące przy wdrożeniu. Instrukcje zmieniające schemat (`CREATE`, `ALTER`, `DROP`) nazywa się skrótem **DDL**.

Na laptopie z 10 wierszami migracja `CREATE INDEX` albo `ALTER TABLE ... ADD CONSTRAINT` trwa kilka milisekund. Na tabeli z 30 milionami wierszy ta sama instrukcja może trwać minuty, a przez ten czas **zapisy, a czasem też odczyty, czekają**.

Większość odmian `ALTER TABLE` potrzebuje najsilniejszej blokady **`ACCESS EXCLUSIVE`** (blokującej nawet zwykłe `SELECT`). Problem pojawia się nawet przy szybkiej zmianie: jeśli na tabeli trwa 8-sekundowy raport, `ALTER TABLE` staje w kolejce za nim, a **wszystkie nowe `SELECT` i `INSERT` stają w kolejce za `ALTER TABLE`** (*lock queue amplification*). Przebieg wygląda tak:

| Czas | Co się dzieje | Skutek |
|---|---|---|
| 0 s | raport zaczyna czytać `sip.przystanki` | trzyma słabą blokadę, która nie przeszkadza innym odczytom ani zapisom |
| 1 s | migracja wykonuje `ALTER TABLE sip.przystanki` | potrzebuje blokady wyłącznej, więc czeka na koniec raportu |
| 2 s | przychodzą zwykłe żądania API | ustawiają się za czekającym `ALTER TABLE` i też stoją |
| 8 s | raport się kończy | dopiero teraz rusza `ALTER TABLE`, a po nim reszta kolejki |

## 1. Złoty bezpiecznik każdej migracji produkcyjnej: `lock_timeout`

Zanim wykonasz jakikolwiek `ALTER TABLE` w migracji produkcyjnej, ustaw krótki limit oczekiwania na zdobycie blokady (**`SET lock_timeout = '2s';`**). Jeśli migracja nie dostanie blokady w tym czasie, kończy się błędem i można ją ponowić, a ruch czeka najwyżej 2 sekundy. Limit dotyczy czekania na blokadę, a nie samego wykonania: długie przepisywanie tabeli nadal ją zablokuje. Po przekroczeniu limitu PostgreSQL zgłasza `canceling statement due to lock timeout`.

```sql
SET lock_timeout = '2s';
ALTER TABLE sip.przystanki ADD COLUMN opis_glosowy text;
RESET lock_timeout;
```

Od PostgreSQL 11 dodanie kolumny z wartością domyślną, także `NOT NULL`, zmienia tylko metadane i nie przepisuje tabeli, o ile wyrażenie `DEFAULT` nie jest ulotne (`VOLATILE`). `DEFAULT false`, `DEFAULT 0` i `DEFAULT now()` są szybkie, a `DEFAULT gen_random_uuid()` przepisuje całą tabelę pod blokadą, bo każdy wiersz potrzebuje innej wartości.

## 2. Trzy operacje bez przestoju: `CONCURRENTLY` oraz `NOT VALID`

### 1. Dodawanie i usuwanie indeksu: zawsze `CONCURRENTLY`
Zwykłe `CREATE INDEX` blokuje wszystkie `INSERT`/`UPDATE`/`DELETE` na tabeli aż do zbudowania indeksu. Z **`CONCURRENTLY`** baza buduje go bez blokowania zapisów. Trwa to dłużej, bo przegląda tabelę dwa razy i czeka na zakończenie starszych transakcji:

```sql
-- UWAGA: CREATE INDEX CONCURRENTLY NIE może działać wewnątrz bloku BEGIN ... COMMIT!
-- W narzędziach takich jak goose dodaj adnotację: -- +goose NO TRANSACTION
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_wykonane_kursy_pojazd
    ON sip.wykonane_kursy (pojazd_nr);
```

> **Pułapka (nieudane `CREATE INDEX CONCURRENTLY` zostawia indeks `INVALID`):** jeśli podczas budowania `CONCURRENTLY` wystąpi błąd (np. naruszenie `UNIQUE` albo przerwanie połączenia), na tabeli zostaje niedokończony indeks oznaczony w `\d` jako `INVALID` (planer go nie używa, ale spowalnia zapisy). Usuń go przez `DROP INDEX CONCURRENTLY ...` i uruchom ponownie po naprawie danych. `IF NOT EXISTS` z przykładu tego nie wykryje: indeks o tej nazwie istnieje, więc powtórzona migracja zakończy się sukcesem i zostawi go w stanie `INVALID`. Po migracji sprawdź `indisvalid` w `pg_index`: `SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;` nie powinno zwrócić żadnego wiersza.

### 2. Dodawanie `FOREIGN KEY` oraz `CHECK` w dwóch krokach (`NOT VALID` → `VALIDATE`)
Zwykłe `ALTER TABLE ... ADD CONSTRAINT ... FOREIGN KEY` sprawdza wszystkie wiersze, a przez ten czas blokuje zapisy w obu tabelach (`SHARE ROW EXCLUSIVE`). Rozbij to na dwa kroki:

`NOT VALID` oznacza „pilnuj tej reguły od teraz, ale starych wierszy jeszcze nie sprawdzaj”. Dzięki temu pierwszy krok nie czyta tabeli i trwa chwilę. Drugi czyta ją całą, ale z blokadą, która nie przeszkadza w zwykłej pracy. Jeśli któryś stary wiersz łamie regułę, `VALIDATE` zgłosi błąd, a więz nadal pilnuje nowych zapisów: poprawiasz dane i uruchamiasz `VALIDATE` ponownie.

```sql
-- Krok 1 (1 ms, krótka blokada metadanych): od tej sekundy wymusza więz dla NOWYCH zapisów,
-- nie skanując jeszcze historycznych wierszy!
SET lock_timeout = '2s';
ALTER TABLE sip.wykonane_kursy
    ADD CONSTRAINT fk_wykonane_linia
    FOREIGN KEY (linia_id) REFERENCES sip.linie(id) NOT VALID;
RESET lock_timeout;

-- Krok 2 (lekka blokada SHARE UPDATE EXCLUSIVE — NIE blokuje ani SELECT, ani INSERT/UPDATE!):
ALTER TABLE sip.wykonane_kursy
    VALIDATE CONSTRAINT fk_wykonane_linia;
```

Kroki muszą być osobnymi transakcjami, inaczej blokada z pierwszego trwa do końca drugiego. (W naszym schemacie `linia_id` ma już klucz obcy; przykład pokazuje samą technikę).

### 3. Bezpieczne dodawanie `NOT NULL` do istniejącej dużej kolumny
Zwykłe `ALTER TABLE t ALTER COLUMN kol SET NOT NULL` musi przeskanować całą tabelę pod `ACCESS EXCLUSIVE`. Na dużej tabeli użyj tymczasowego `CHECK ... NOT VALID`:

1. `ALTER TABLE t ADD CONSTRAINT chk_kol_nn CHECK (kol IS NOT NULL) NOT VALID;` (bez skanowania),
2. `ALTER TABLE t VALIDATE CONSTRAINT chk_kol_nn;` (skan **bez blokowania zapisów i odczytów**),
3. `ALTER TABLE t ALTER COLUMN kol SET NOT NULL; ALTER TABLE t DROP CONSTRAINT chk_kol_nn;` — od PostgreSQL 12 baza korzysta ze sprawdzonego `CHECK (kol IS NOT NULL)` i **nie skanuje tabeli ponownie**. PostgreSQL 18 pozwala dodać samo `NOT NULL` jako `NOT VALID`.

## 3. Wzorzec *Expand & Contract* (zmiana nazwy lub typu kolumny bez przestoju)

Zmiana nazwy kolumny trwa w bazie milisekundy, a mimo to potrafi wyłączyć usługę. Podczas *rolling update* (wdrożenia, w którym instancje aplikacji wymienia się po kolei, żeby usługa działała cały czas) albo między wykonaniem migracji SQL a restartem kontenera Go stara i nowa wersja aplikacji działają jednocześnie na tym samym schemacie. Dlatego **nie wykonuj `ALTER TABLE ... RENAME COLUMN` ani `DROP COLUMN` w tym samym wdrożeniu co zmiana kodu Go**.

Rozbij zmianę (np. `kierunek` → `cel_podrozy`) na etapy, z których każdy działa z poprzednią i następną wersją kodu:

1. **Expand (Rozszerz):** migracja dodaje nową kolumnę `cel_podrozy text` (opcjonalną). Nowa wersja Go zaczyna **zapisywać do obu kolumn** (lub robi to lekki trigger `BEFORE INSERT OR UPDATE`), a czyta nadal ze starej. Dopiero gdy **wszystkie** instancje zapisują do obu kolumn, wykonujesz *backfill*, czyli uzupełnienie starych wierszy w małych paczkach, każdą w osobnej transakcji. Wcześniej uruchomiony pominie wiersze dodane przez starą wersję kodu; trigger nie ma tego ograniczenia.
2. **Migrate (Przełącz):** po uzupełnieniu wszystkich wierszy i sprawdzeniu `NOT NULL` wdrażasz wersję Go, która czyta z `cel_podrozy`, ale **nadal zapisuje do obu kolumn**. W trakcie wdrożenia i po ewentualnym wycofaniu działa jeszcze wersja czytająca `kierunek`, która bez tego widziałaby nieaktualne dane.
3. **Contract (Zwiń):** migracja zdejmuje `NOT NULL` ze starej kolumny (inaczej `INSERT` bez niej się nie uda), a kolejne wydanie przestaje do niej zapisywać. Gdy żadna działająca instancja nie używa już `kierunek`, wykonujesz `ALTER TABLE ... DROP COLUMN kierunek`.

Po stronie SQL te etapy wyglądają tak. Każdy blok należy do innego wdrożenia:

```sql
-- Expand: nowa, opcjonalna kolumna
ALTER TABLE sip.warianty_trasy ADD COLUMN cel_podrozy text;

-- Backfill: jedna paczka; powtarzaj, aż baza odpowie "UPDATE 0"
UPDATE sip.warianty_trasy
SET cel_podrozy = kierunek
WHERE id IN (
    SELECT id FROM sip.warianty_trasy
    WHERE cel_podrozy IS NULL
    ORDER BY id
    LIMIT 1000
);

-- Contract, część 1: nowy kod może już nie podawać starej kolumny
ALTER TABLE sip.warianty_trasy ALTER COLUMN kierunek DROP NOT NULL;

-- Contract, część 2: dopiero gdy żadna instancja jej nie używa
ALTER TABLE sip.warianty_trasy DROP COLUMN kierunek;
```

Kolumna `cel_podrozy` przechodzi tu całą drogę. *Backfill* wybiera najwyżej 1000 wierszy, którym brakuje nowej wartości, i uzupełnia je jedną instrukcją, więc blokady trwają tyle, ile przetworzenie paczki. Przerwany proces można uruchomić ponownie, bo warunek `cel_podrozy IS NULL` pomija to, co już zrobione. Dwie ostatnie instrukcje są nieodwracalne w różnym stopniu: zdjęte `NOT NULL` da się założyć z powrotem (po uzupełnieniu pustych wartości), a usuniętej kolumny razem z danymi odzyskasz już tylko z kopii zapasowej.

## Ćwiczenia

1. **Dlaczego hurtowy *backfill* `UPDATE t SET nowa = stara;` na 40 mln wierszy jest niebezpieczny?** Podaj dwie konsekwencje wykonania go w jednej transakcji i opisz lepszy sposób.
2. **Kolejność w CI/CD (usuwanie kolumny):** chcesz całkowicie usunąć nieużywaną już biznesowo kolumnę `stary_kod` z tabeli `sip.linie`. Co wdrażasz najpierw na produkcję: wersję kodu Go bez `stary_kod` w zapytaniach `SELECT`/`INSERT`, czy migrację SQL `ALTER TABLE sip.linie DROP COLUMN stary_kod`?

<details><summary>Rozwiązania referencyjne</summary>

1. Jeden `UPDATE` 40 mln wierszy: (a) może podwoić rozmiar tabeli na dysku (MVCC tworzy 40 mln nowych krotek i zostawia 40 mln martwych naraz), (b) trzyma wielominutowe blokady wierszy na całej tabeli i generuje dużo WAL, przez co replika się opóźnia. *Backfill* wykonuj w pętli w Go w paczkach po `5 000–10 000` wierszy (`WHERE id > $last_id AND id <= $last_id + 5000 AND nowa IS NULL`), dając `autovacuum` czas na posprzątanie martwych krotek między paczkami.
2. **Najpierw wdrażasz kod Go**, który nie wymienia `stary_kod` w żadnym zapytaniu (`SELECT *` też się liczy, dlatego lepiej wymieniać kolumny). Jeśli kolumna ma `NOT NULL` bez wartości domyślnej, wcześniej zdejmij to ograniczenie. Gdy wszystkie stare kontenery są wyłączone, uruchamiasz w następnym kroku migrację `DROP COLUMN stary_kod`.

</details>

## Ściągawka

| Niebezpieczny DDL (blokuje ruch) | Bezprzestojowy odpowiednik (Zero-Downtime) |
|---|---|
| Brak limitu czekania na blokadę | `SET lock_timeout = '2s';` przed każdym `ALTER TABLE` |
| `CREATE INDEX ...` / `DROP INDEX ...` | `CREATE INDEX CONCURRENTLY ...` (poza transakcją) |
| `ADD CONSTRAINT ... FOREIGN KEY / CHECK` | `ADD CONSTRAINT ... NOT VALID;` → `VALIDATE CONSTRAINT ...;` |
| `ALTER COLUMN x SET NOT NULL` (duża tabela) | `CHECK (x IS NOT NULL) NOT VALID` → `VALIDATE` → `SET NOT NULL` → `DROP CONSTRAINT` |
| `RENAME COLUMN` / zmiana typu w 1 kroku | **Expand & Contract** + *backfill* w paczkach |

## Podsumowanie

1. Każda migracja DDL na działającej bazie powinna mieć ustawiony krótki `SET lock_timeout = '2s'`, aby ruch nie czekał w kolejce blokad za wolnym zapytaniem.
2. Na istniejących dużych tabelach twórz indeksy z flagą `CONCURRENTLY` (poza transakcją), a więzy `FOREIGN KEY`, `CHECK` i `NOT NULL` dodawaj dwuetapowo przez `NOT VALID` + `VALIDATE CONSTRAINT`.
3. Zmiany łamiące kompatybilność wsteczną prowadź wzorcem *Expand & Contract*, bo podczas wdrożenia baza obsługuje jednocześnie starą i nową wersję aplikacji.

<!-- nawigacja -->

---

**Poprzedni moduł:** [3. Zdarzenia z bazy: `LISTEN`/`NOTIFY` i Outbox](03-listen-notify-outbox.md) · **Następny moduł:** [5. Testowanie schematu, zapytań i realistyczne dane](05-testowanie-generate-series.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
