---
id: "7"
title: "Funkcje i triggery PL/pgSQL — kiedy warto"
difficulty: "intermediate"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/06-integracja-go-pgx-sqlc.md"
---

# 7. Funkcje i triggery PL/pgSQL — kiedy warto

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [6. Współpraca aplikacji (Go) z PostgreSQL](06-integracja-go-pgx-sqlc.md)
- **Cele nauki:**
  1. Ustalić, **co należy do kodu w Go** (logika domenowa, integracje, orkiestracja), a **co może zrobić mały trigger PL/pgSQL** (`updated_at` oraz ślad audytowy `audit.zmiany`).
  2. Napisać i przetestować generyczny trigger `audit.zapisz_zmiane()` używający `to_jsonb(OLD)` i `to_jsonb(NEW)`.
  3. Znać pułapki wydajnościowe i transakcyjne ukrytych kaskad triggerów.

---

**Trigger** to funkcja, którą baza uruchamia sama przy zmianie wiersza. W PostgreSQL pisze się ją zwykle w **PL/pgSQL**, czyli SQL rozszerzonym o zmienne, warunki i pętle. Logika biznesowa w triggerach i procedurach jest trudna do testowania i debugowania, a kod aplikacji nie pokazuje, że się wykona. Z kolei `updated_at` i wpisy do `audit.zmiany` ustawiane ręcznie w kilkudziesięciu miejscach aplikacji łatwo gdzieś pominąć.

Potrzebny jest więc podział: co zostaje w aplikacji, a co baza powinna robić sama.

Typowy przypadek: przy wyjaśnianiu incydentu okazuje się, że linię wyłączono, a w historii zmian nie ma śladu, bo ktoś zrobił to poleceniem w konsoli, z pominięciem aplikacji. W module napiszesz dla schematu `sip` dwa triggery, jeden ustawiający `updated_at` i jeden zapisujący historię zmian, i sprawdzisz skutki uboczne, o których łatwo zapomnieć.

## 1. Zdrowa granica: kiedy Go, a kiedy trigger PL/pgSQL?

Przy każdej regule warto zadać dwa pytania: czy musi zadziałać także wtedy, gdy zapis omija aplikację, i czy ktoś czytający kod zrozumie zachowanie systemu bez zaglądania do bazy.

- **W kodzie aplikacji (Go):** reguły biznesowe i cennikowe, procesy wielokrokowe, autoryzacja ról aplikacyjnych, komunikacja z innymi systemami, walidacje wymagające testów jednostkowych.
- **W prostym triggerze PL/pgSQL:** techniczne reguły, które muszą zadziałać niezależnie od tego, czy zmianę wykonał serwis Go, narzędzie administracyjne czy migracja naprawcza:
  1. automatyczna aktualizacja kolumny **`updated_at := now()`** przed `UPDATE`,
  2. generyczny zapis zmiany przed/po do **`audit.zmiany`**,
  3. przejściowy zapis lustrzany do nowej kolumny podczas migracji *Expand & Contract*.

## 2. Dwa sprawdzone triggery produkcyjne na schemacie `sip`

Trigger składa się z dwóch obiektów: funkcji (`CREATE FUNCTION ... RETURNS trigger`) i deklaracji (`CREATE TRIGGER`), która mówi, kiedy ją uruchomić. Deklaracja odpowiada na trzy pytania:

- **kiedy:** `BEFORE` (przed zapisem, można jeszcze zmienić wiersz) albo `AFTER` (po zapisie),
- **po czym:** `INSERT`, `UPDATE`, `DELETE`,
- **ile razy:** `FOR EACH ROW` (dla każdego zmienionego wiersza) albo `FOR EACH STATEMENT` (raz na instrukcję).

W funkcji triggera wierszowego zmienna `OLD` to wiersz przed zmianą, `NEW` po zmianie, a `TG_OP` to nazwa operacji.

### 1. Lekki trigger `BEFORE UPDATE` dla `updated_at`

Zmiana pola `NEW.updated_at` w triggerze **`BEFORE UPDATE`** odbywa się przed zapisaniem nowej wersji wiersza, więc nie wymaga drugiego `UPDATE`.

```sql
CREATE OR REPLACE FUNCTION sip.ustaw_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_warianty_updated_at
BEFORE UPDATE ON sip.warianty_trasy
FOR EACH ROW
WHEN (OLD.* IS DISTINCT FROM NEW.*)
EXECUTE FUNCTION sip.ustaw_updated_at();
```

Dzięki **`WHEN (OLD.* IS DISTINCT FROM NEW.*)`** `UPDATE`, który nie zmienia żadnej wartości, nie uruchamia triggera i nie przesuwa znacznika. Nowa wersja wiersza i tak powstaje. `IS DISTINCT FROM` to porównanie, które traktuje `NULL` jak zwykłą wartość: zwykłe `<>` dla zmiany z `NULL` na tekst dałoby `NULL`, czyli „nie uruchamiaj”. `now()` zwraca początek transakcji, więc przy długich transakcjach późniejszy zapis może mieć wcześniejszy `updated_at`; nie używaj tej kolumny jako kursora synchronizacji.

### 2. Uniwersalny trigger audytowy `AFTER UPDATE OR DELETE` z `to_jsonb`

Dzięki `to_jsonb(OLD)` i `to_jsonb(NEW)` **jedna krótka funkcja PL/pgSQL** obsługuje wiele tabel bez wymieniania ich kolumn. Nazwy kolumn klucza dostaje jako argumenty triggera (`TG_ARGV`), więc działa także na tabeli z kluczem złożonym, np. `sip.wariant_przystanki` z `('wariant_id', 'kolejnosc')` (przykład na schemacie [`sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql)).

Funkcja robi trzy rzeczy. Zamienia stary i nowy wiersz na `jsonb`, dzięki czemu nie musi znać nazw kolumn. Składa identyfikator rekordu: `unnest(TG_ARGV) WITH ORDINALITY` rozwija argumenty triggera w wiersze z numerami, a `string_agg` łączy wartości tych kolumn przecinkiem. Na końcu dopisuje wiersz do `audit.zmiany`:

```sql
CREATE OR REPLACE FUNCTION audit.zapisz_zmiane()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    stary jsonb := to_jsonb(OLD);
    nowy  jsonb := CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(NEW) END;
    klucz text;
BEGIN
    SELECT string_agg(coalesce(nowy, stary) ->> kolumna, ',' ORDER BY nr) INTO klucz
    FROM unnest(TG_ARGV) WITH ORDINALITY AS a(kolumna, nr);

    INSERT INTO audit.zmiany (tabela, rekord_id, akcja, autor, przed, po)
    VALUES (TG_TABLE_NAME, klucz, TG_OP,
            coalesce(nullif(current_setting('app.user_id', true), ''), session_user),
            stary, nowy);
    RETURN NULL; -- wynik triggera AFTER jest ignorowany
END;
$$;

CREATE TRIGGER trg_linie_audit_update
AFTER UPDATE ON sip.linie
FOR EACH ROW
WHEN (OLD.* IS DISTINCT FROM NEW.*)
EXECUTE FUNCTION audit.zapisz_zmiane('id');

CREATE TRIGGER trg_linie_audit_delete
AFTER DELETE ON sip.linie
FOR EACH ROW EXECUTE FUNCTION audit.zapisz_zmiane('id');

-- Test zmiany aktywności nocnej linii N32:
BEGIN;
SELECT set_config('app.user_id', 'dyspozytor:42', true);
UPDATE sip.linie SET aktywna = true WHERE numer = 'N32';
COMMIT;

SELECT tabela, rekord_id, akcja, autor, przed->>'aktywna' AS bylo, po->>'aktywna' AS jest
FROM audit.zmiany;
```

Wynik z PostgreSQL 17:

```text
 tabela | rekord_id | akcja  |     autor     | bylo  | jest
--------+-----------+--------+---------------+-------+------
 linie  | 4         | UPDATE | dyspozytor:42 | false | true
(1 row)
```

Wynik to jeden wpis: w tabeli `linie` rekord o `id` równym 4, czyli linia `N32`, dostał `aktywna = true` w miejsce `false`. Autorem jest `dyspozytor:42`, wartość ustawiona przez `set_config` w tej samej transakcji.

Szczegóły, które mają tu znaczenie:

- **Dwa triggery zamiast jednego.** Warunek `WHEN (OLD.* IS DISTINCT FROM NEW.*)` nie wpuszcza do audytu pustych `UPDATE`, ale przy `DELETE` nie ma `NEW`, więc usuwanie potrzebuje osobnego triggera.
- **`autor`** pochodzi z ustawienia, które aplikacja podaje na początku transakcji. Przy zmianie z konsoli lub migracji go nie ma i w audycie zostaje nazwa roli.
- **Funkcja działa z uprawnieniami wywołującego.** Rola aplikacji potrzebuje `USAGE` na schemacie `audit` i `INSERT` na `audit.zmiany` (moduł 8), bo bez nich `UPDATE` na `sip.linie` się nie powiedzie.
- **Nie zakładaj triggera na tabelach z hasłami i tokenami**, bo `to_jsonb` zapisze je w całości.

> **Pułapka (trigger działa w TEJ SAMEJ transakcji):** wyjątek zgłoszony w triggerze (`RAISE EXCEPTION`) wycofa **całą transakcję**, a powolne zapytanie w nim (np. do niezaindeksowanej tabeli) ją spowolni. Nie wywołuj też z triggera rozszerzeń wykonujących połączenia HTTP (np. `http_post`), bo awaria zewnętrznego serwera zablokuje zapis do bazy.

## Ćwiczenia

1. **`BEFORE` vs `AFTER` i `RETURN NULL`:** co się stanie z operacją `UPDATE sip.warianty_trasy ...`, jeśli w funkcji triggera `BEFORE UPDATE FOR EACH ROW` zamiast `RETURN NEW;` jest `RETURN NULL;`?
2. **Wydajność `FOR EACH ROW` przy masowym `DELETE`:** jednym poleceniem usuwasz `100 000` wierszy z tabeli, która ma trigger `FOR EACH ROW`. Ile razy wykona się funkcja PL/pgSQL i jak można zoptymalizować logowanie masowych operacji za pomocą `REFERENCING OLD TABLE AS ... FOR EACH STATEMENT`?

<details><summary>Rozwiązania referencyjne</summary>

1. W triggerze **`BEFORE ... FOR EACH ROW`** zwrócenie `NULL` oznacza: **„pomiń operację na tym wierszu bez zgłaszania błędu”**. `UPDATE` zakończy się powodzeniem, ale zmieni `0` wierszy. Kończ `BEFORE INSERT/UPDATE` instrukcją `RETURN NEW;` (a `BEFORE DELETE` instrukcją `RETURN OLD;`).
2. Trigger `FOR EACH ROW` wywoła funkcję PL/pgSQL **100 000 razy** (raz dla każdego wiersza). W PostgreSQL możesz zdefiniować trigger `AFTER DELETE ON ... REFERENCING OLD TABLE AS skasowane_wiersze FOR EACH STATEMENT`, który wywoła funkcję **tylko 1 raz** i wstawi wszystkie rekordy jednym `INSERT INTO audit.zmiany ... SELECT ... FROM skasowane_wiersze`.

</details>

## Ściągawka

| Zasada / element PL/pgSQL | Znaczenie |
|---|---|
| `BEFORE INSERT OR UPDATE` + `RETURN NEW` | Modyfikacja lub walidacja zapisywanego wiersza w locie (np. `updated_at`) |
| `WHEN (OLD.* IS DISTINCT FROM NEW.*)` | Pomija wywołanie triggera, gdy `UPDATE` faktycznie nic nie zmienił w wierszu |
| `AFTER UPDATE OR DELETE` + `to_jsonb(OLD/NEW)` | Zapis śladu audytowego po zmianie wiersza, w tej samej transakcji |
| `FOR EACH STATEMENT` + `REFERENCING ... TABLE` | Jedno wywołanie dla całej instrukcji zamiast jednego na wiersz |

## Podsumowanie

1. Trzymaj logikę biznesową i procesy domenowe w testowalnym kodzie Go, a triggery PL/pgSQL ograniczaj do prostych, technicznych zadań przekrojowych (`updated_at`, `audit.zmiany`).
2. W triggerach `BEFORE ... FOR EACH ROW` musisz zwrócić `RETURN NEW` (lub `OLD` przy `DELETE`), bo `RETURN NULL` pomija zapis wiersza bez błędu.
3. Używaj warunku `WHEN (OLD.* IS DISTINCT FROM NEW.*)`, także w triggerze audytowym, aby powtórzone zapisy bez zmian nie tworzyły wpisów.

<!-- nawigacja -->

---

**Poprzedni moduł:** [6. Współpraca aplikacji (Go) z PostgreSQL](06-integracja-go-pgx-sqlc.md) · **Następny moduł:** [8. Role, uprawnienia i Row-Level Security (RLS)](08-role-rls.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
