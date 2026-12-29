---
id: "9"
title: "Wersjonowanie rozkładów, dane historyczne i audyt"
difficulty: "advanced"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/08-czas-kalendarze-zakresy.md"
---

# 9. Wersjonowanie rozkładów, dane historyczne i audyt

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [8. Czas, kalendarze i zakresy dat (`daterange`, `tstzrange`)](08-czas-kalendarze-zakresy.md)
- **Cele nauki:**
  1. Rozdzielać dwie niezależne osie czasu: **`valid_time`** (kiedy fakt obowiązuje w świecie rzeczywistym) oraz **`transaction_time`** (kiedy fakt zapisano w bazie).
  2. Projektować cykl publikacji wersji rozkładu (`draft → published → archived`) pozwalający przygotowywać przyszłe rozkłady bez psucia bieżących i historycznych.
  3. Zbudować w osobnym schemacie `audit` dziennik zmian (`audit.zmiany`).

---

Jest 20 sierpnia. Planiści układają nowy, powakacyjny rozkład jazdy linii `175`, który ma wejść w życie **1 września**. Gdyby nadpisali (`UPDATE`) aktualne wiersze trasy i godzin odjazdów w miejscu:

1. Pasażerowie sprawdzający aplikację 21 sierpnia zobaczyliby już wrześniowe godziny odjazdów.
2. Gdyby 5 września wpłynęła reklamacja dotycząca kursu z 18 sierpnia, system nie potrafiłby już odpowiedzieć, jaki rozkład obowiązywał 18 sierpnia.

Rozwiązaniem jest jawne wersjonowanie wzdłuż dwóch osi czasu. **Wersjonowanie** oznacza, że zamiast zmieniać wiersz, dodajesz nowy i zapisujesz przy każdym, kiedy obowiązuje. Stare wersje zostają w bazie i odpowiadają na pytania o przeszłość.

Takie pytania pojawiają się wszędzie, gdzie po czasie trzeba ustalić, co wtedy obowiązywało i kto to zmienił: przy cennikach, regulaminach i umowach. Zwykły `UPDATE` nie zostawia odpowiedzi. Zobaczysz najpierw, czym różni się czas obowiązywania od czasu zapisu, potem przejdziesz przez publikację nowej wersji rozkładu w jednej transakcji, a na końcu zbudujesz dziennik zmian, który odpowiada na pytanie o autora.

## 1. Dwie osie czasu: `valid_time` vs `transaction_time`

Regulaminy, cenniki, umowy i rozkłady jazdy wymagają odpowiedzi na dwa różne pytania o czas:

- **`valid_time` (czas obowiązywania / biznesowy):** *„w jakim przedziale dat w świecie pasażerów ten rozkład jest ważny?”* — w naszej tabeli `sip.wersje_rozkladu` jest to kolumna **`okres daterange`**, która może leżeć zarówno w przeszłości, teraźniejszości, jak i **przyszłości** (`[2026-09-01, 2027-01-01)`).
- **`transaction_time` (czas zapisu / systemowy):** *„kiedy dyspozytor utworzył lub zatwierdził tę wersję w bazie danych?”* — to kolumny takie jak `utworzono_o timestamptz` oraz `opublikowano_o timestamptz` (np. `2026-08-20 10:00:00+00`).

Same znaczniki czasu nie odtworzą jednak stanu bazy z wybranej chwili, np. „co system pokazywał 21 sierpnia o rozkładzie na wrzesień”, jeśli wiersz później zmieniono. Pełny model dwuosiowy (*bitemporalny*) zapisuje dla każdej wersji także zakres czasu, w którym była zapisana w bazie. Tutaj tę lukę częściowo wypełnia dziennik audytu z sekcji 3.

## 2. Cykl życia niemutowalnych wersji (`draft → published → archived`)

Tabela `sip.wersje_rozkladu` z naszego schematu [`sql/01-sip-pelny-schemat.sql`](sql/01-sip-pelny-schemat.sql):

```sql
CREATE TABLE sip.wersje_rozkladu (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id        bigint NOT NULL REFERENCES sip.linie(id),
    status          text NOT NULL CHECK (status IN ('draft', 'published', 'archived')),
    okres           daterange NOT NULL CHECK (NOT isempty(okres)),
    opublikowano_o  timestamptz,
    EXCLUDE USING gist (linia_id WITH =, okres WITH &&) WHERE (status = 'published')
);
```

Kolumna `status` mówi, na jakim etapie jest wersja, a więz `EXCLUDE` z klauzulą `WHERE (status = 'published')` pilnuje nakładania tylko między wersjami opublikowanymi. Taki więz nazywa się częściowym.

Przebieg pracy w aplikacji:

1. **Faza robocza (`draft`):** planista tworzy nową wersję (nowy wiersz) ze statusem `'draft'` i okresem `'[2026-12-15, 2027-03-01)'`. W pełnym modelu kursy wskazywałyby swoją wersję (np. kolumną `wersja_id`, której nasz uproszczony schemat nie ma), a planista mógłby je edytować, dopóki status to `'draft'`; a częściowy więz `WHERE (status = 'published')` pozwala na to, by roboczy projekt nachodził na obecnie obowiązujący rozkład.
2. **Atomowa publikacja w jednej transakcji:** „atomowa” znaczy, że pasażerowie zobaczą albo stan sprzed publikacji, albo po niej, nigdy połowiczny (np. z dziurą, w której nie obowiązuje nic). Gdy rozkład jest gotowy do wejścia od `2026-12-15`, w jednej transakcji skracasz prawy koniec starej wersji do `'2026-12-15'` i przełączasz nową wersję na `'published'`:
   ```sql
   BEGIN;
   -- 1. Domykamy obecny rozkład dokładnie na granicy wejścia nowego [..., 2026-12-15)
   UPDATE sip.wersje_rozkladu
   SET okres = daterange(lower(okres), DATE '2026-12-15', '[)')
   WHERE id = 1 AND status = 'published';

   -- 2. Publikujemy nową wersję [2026-12-15, 2027-03-01) — zero luki i zero kolizji!
   UPDATE sip.wersje_rozkladu
   SET status = 'published', opublikowano_o = now()
   WHERE id = 2 AND status = 'draft';
   COMMIT;
   ```

   Aplikacja musi sprawdzić, czy każdy `UPDATE` zmienił dokładnie jeden wiersz. Jeśli ktoś w międzyczasie opublikował lub wycofał którąś z wersji, warunek na `status` nie znajdzie wiersza, a `COMMIT` i tak się powiedzie. Skrócona wersja nr 1 zostaje w stanie `'published'`: to ona odpowiada na pytania o dni sprzed 15 grudnia. `'archived'` oznacza w tym modelu wersję wycofaną, której zapytania o rozkład nie biorą pod uwagę.
3. **Zasada niemutowalności:** po przejściu wersji w `'published'` aplikacja nie zmienia jej treści; wyjątkiem jest skrócenie `okres`. Korekta od przyszłego poniedziałku tworzy kolejną wersję. Dzięki temu zapytanie o rozkład na dowolny dzień (wczoraj, dziś, za dwa tygodnie) to jeden warunek:
   `WHERE status = 'published' AND okres @> $1::date`.

## 3. Dziennik audytowy (`audit.zmiany`) w osobnym schemacie

Niezależnie od wersjonowania rozkładów w firmach transportowych często trzeba wiedzieć, *kto, kiedy i z jakiej wartości na jaką zmienił konfigurację linii lub tablicy*. Zamiast dodawać do każdej tabeli kolumny `zmodyfikowal_...`, które pamiętają tylko ostatnią zmianę, trzymamy tabelę `zmiany` w **oddzielnym schemacie `audit`** (do którego zwykła rola aplikacyjna może mieć prawo `INSERT`, ale **brak prawa `UPDATE` i `DELETE`**):

```sql
CREATE TABLE audit.zmiany (
    id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tabela    text NOT NULL,
    rekord_id text NOT NULL,
    akcja     text NOT NULL CHECK (akcja IN ('INSERT', 'UPDATE', 'DELETE')),
    autor     text,
    przed     jsonb,
    po        jsonb,
    kiedy     timestamptz NOT NULL DEFAULT now()
);
```

Każdy wpis opisuje jedną zmianę: której tabeli i którego rekordu dotyczy, co zrobiono, kto to zrobił oraz jak wiersz wyglądał `przed` i `po`. Obie wersje wiersza trafiają do `JSONB`, dzięki czemu jedna tabela audytu obsłuży tabele o różnych kolumnach. Przy `INSERT` pole `przed` jest puste, a przy `DELETE` puste jest `po`.

**Trigger** to funkcja, którą baza uruchamia sama przy każdej zmianie wiersza w tabeli, więc audytu nie da się pominąć, zapominając o nim w kodzie. W części 4 (moduł 7) jest trigger PL/pgSQL wykorzystujący `to_jsonb(OLD)` i `to_jsonb(NEW)`, który wypełnia `audit.zmiany` dla wybranych tabel. Wpis powstaje wtedy w tej samej transakcji co zmiana. Odebranie uprawnień nie dotyczy właściciela tabeli ani superużytkownika, więc aplikacja powinna łączyć się inną rolą niż ta, która tworzy schemat. Zaplanuj też usuwanie starych wpisów, zwłaszcza że `przed` i `po` mogą zawierać dane osobowe.

> **Pułapka:** nie zakładaj takiego triggera na tabele telemetryczne, np. `sip.pozycje_pojazdow`: każdy zapis GPS tworzyłby drugi, większy wiersz w audycie. Audyt stosuj do tabel konfiguracyjnych i administracyjnych zmienianych przez ludzi lub procesy zarządcze.

## Ćwiczenia

1. **Cofnięcie przyszłego rozkładu:** 20 sierpnia opublikowano wersję nr 2 obowiązującą od `2026-12-15` (skracając wcześniej wersję nr 1 do `2026-12-15`). Dwa dni później zarząd przesuwa reformę na styczeń. Jak wycofasz wersję nr 2 jeszcze przed `2026-12-15`?
2. **Przekazywanie autora zmiany z aplikacji Go do audytu w bazie:** połączenia z bazy pochodzą ze wspólnej puli `pgxpool` (wszystkie łączą się jako ten sam użytkownik techniczny `sip_app_rw`, więc `current_user` w SQL zawsze zwróci `'sip_app_rw'`). Jak przekażesz identyfikator zalogowanego dyspozytora do sesji transakcji PostgreSQL?

<details><summary>Rozwiązania referencyjne</summary>

1. W jednej transakcji zmieniasz status wersji nr 2 na `'archived'` (lub z powrotem na `'draft'`), a wersji nr 1 wydłużasz prawą granicę `okres` z powrotem do pierwotnej daty `daterange(lower(okres), DATE '2027-01-01', '[)')`. Kolejność ma znaczenie: gdyby najpierw wydłużyć wersję nr 1, więz `EXCLUDE` odrzuciłby zmianę, bo wersja nr 2 jest jeszcze opublikowana.
2. Na początku transakcji w Go ustawiasz parametr ważny wyłącznie do końca tej transakcji (`SET LOCAL` / `set_config(..., true)`):
   ```sql
   SELECT set_config('app.user_id', 'dyspozytor:anna.kowalska', true);
   ```
   Trigger w bazie odczytuje go przez `current_setting('app.user_id', true)` — po `COMMIT`/`ROLLBACK` ustawienie przestaje obowiązywać i nie trafia do kolejnego żądania korzystającego z tego połączenia. W tej samej sesji `current_setting` zwraca potem pusty napis zamiast `NULL`, więc trigger powinien użyć `nullif(current_setting('app.user_id', true), '')`.

</details>

## Ściągawka

| Pojęcie / wzorzec | Rola w systemie |
|---|---|
| **`valid_time` (`okres daterange`)** | Od kiedy do kiedy wersja obowiązuje pasażerów (przeszłość / dziś / przyszłość) |
| **`transaction_time` (`opublikowano_o`)** | Kiedy fakt zapisano lub zatwierdzono w bazie |
| **`draft → published → archived`** | Edycja szkicu bez wpływu na pasażerów, brak zmian treści po publikacji |
| `EXCLUDE USING gist (...) WHERE (status = 'published')` | Brak nakładających się opublikowanych wersji jednej linii |
| `audit.zmiany` (`przed jsonb`, `po jsonb`) | Kto, kiedy i co zmienił w konfiguracji |

## Podsumowanie

1. Oddzielenie `valid_time` (`okres daterange`) od `transaction_time` (`opublikowano_o`) pozwala publikować przyszłe rozkłady z wyprzedzeniem i sprawdzać, jaki rozkład obowiązywał w wybranym dniu.
2. Nie zmieniaj treści opublikowanych wersji, a styk kolejnych wersji realizuj przedziałami półotwartymi `[od, do)`.
3. Wydziel tabelę `audit.zmiany` do osobnego schematu `audit` bez praw `DELETE`/`UPDATE` dla konta aplikacji i używaj jej tylko dla tabel konfiguracyjnych oraz biznesowych, nie dla surowej telemetrii GPS.

<!-- nawigacja -->

---

**Poprzedni moduł:** [8. Czas, kalendarze i zakresy dat (`daterange`, `tstzrange`)](08-czas-kalendarze-zakresy.md) · **Następny moduł:** [10. Modelowanie tras, wariantów, kursów i przesiadek](10-trasy-warianty-kursy-sip.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
