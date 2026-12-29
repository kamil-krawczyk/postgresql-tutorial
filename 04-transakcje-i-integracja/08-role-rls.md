---
id: "8"
title: "Role, uprawnienia i Row-Level Security (RLS)"
difficulty: "advanced"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/07-plpgsql-triggery.md"
---

# 8. Role, uprawnienia i Row-Level Security (RLS)

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [7. Funkcje i triggery PL/pgSQL — kiedy warto](07-plpgsql-triggery.md)
- **Cele nauki:**
  1. Wdrożyć zasadę najmniejszych uprawnień (*Least Privilege*) za pomocą trzech osobnych ról: **`sip_migrator`**, **`sip_app_rw`** oraz **`sip_analyst_ro`** (+ `ALTER DEFAULT PRIVILEGES`).
  2. Zbudować ochronę wierszy (**Row-Level Security, RLS**), która izoluje dane różnych przewoźników w samej bazie.
  3. Przekazywać identyfikator klienta (*tenanta*) z puli `pgxpool` przez **`SET LOCAL`** wewnątrz transakcji.

---

Lokalnie aplikacja często łączy się z bazą jako superużytkownik albo właściciel bazy. Na produkcji błąd w kodzie lub wykradzione hasło dają wtedy pełne prawo do `DROP SCHEMA sip CASCADE`, wyłączenia audytu i odczytu danych wszystkich miast oraz przewoźników.

Podobnie jest z danymi wielu klientów w jednych tabelach: dopóki rozdziela je tylko kod aplikacji, każde nowe zapytanie to okazja do wycieku. Oba ryzyka da się ograniczyć w samej bazie, która sprawdza uprawnienia niezależnie od tego, co robi kod. Najpierw podzielisz dostęp na konta o różnych prawach, tak żeby serwer HTTP nie mógł zmieniać struktury schematu ani kasować dziennika audytu. Potem włączysz filtr wierszy (*Row-Level Security*) i zobaczysz, jak przekazać mu tożsamość klienta, gdy połączenia pochodzą z puli. Wyjdą przy tym miejsca, w których ten filtr nie działa, i warto je znać, zanim zaczniesz na nim polegać.

## 1. Architektura trzech ról: `sip_migrator`, `sip_app_rw`, `sip_analyst_ro`

**Rola** w PostgreSQL to konto: może się logować (`LOGIN`), posiadać obiekty i dostawać uprawnienia. Nowa rola bez uprawnień nie odczyta żadnej tabeli. Prawa nadaje `GRANT`, odbiera `REVOKE`, a dostęp do tabeli wymaga dwóch rzeczy: `USAGE` na schemacie, w którym leży, oraz prawa do samej tabeli (`SELECT`, `INSERT` itd.). Właściciel obiektu może z nim zrobić wszystko, łącznie z usunięciem.

Na produkcji dostęp dzielimy na trzy konta:

1. **`sip_migrator` (właściciel obiektów schematu `sip` i `audit`):** używany **tylko** przez zadanie migracji podczas wdrożenia (`CREATE`, `ALTER`, `DROP`). Działające serwery HTTP nie znają jego hasła.
2. **`sip_app_rw` (konto backendu):** ma `USAGE` na schemacie `sip`, prawo `SELECT, INSERT, UPDATE, DELETE` na tabelach biznesowych oraz tylko `INSERT` na `audit.zmiany`, **bez prawa do `DROP TABLE`, `TRUNCATE` i usuwania wpisów audytu**.
3. **`sip_analyst_ro` (raporty BI / podgląd diagnostyczny):** tylko `SELECT` (oraz krótki `statement_timeout`, np. `ALTER ROLE sip_analyst_ro SET statement_timeout = '10s'`, żeby kosztowne zapytanie nie obciążyło serwera).

```sql
-- Wykonywane jako administrator podczas inicjalizacji środowiska:
CREATE ROLE sip_migrator LOGIN PASSWORD '...';
CREATE ROLE sip_app_rw   LOGIN PASSWORD '...';
CREATE ROLE sip_analyst_ro LOGIN PASSWORD '...';

-- Istniejące schematy, tabele i widoki przekazujemy roli migrującej:
ALTER SCHEMA sip OWNER TO sip_migrator;
ALTER SCHEMA audit OWNER TO sip_migrator;
DO $$
DECLARE
    obiekt regclass;
BEGIN
    FOR obiekt IN
        SELECT oid FROM pg_class
        WHERE relnamespace IN ('sip'::regnamespace, 'audit'::regnamespace)
          AND relkind IN ('r', 'p', 'v', 'm')
    LOOP
        EXECUTE format('ALTER TABLE %s OWNER TO sip_migrator', obiekt);
    END LOOP;
END;
$$;

-- Odbieramy domyślne prawa w public i nadajemy precyzyjne uprawnienia w sip:
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

GRANT USAGE ON SCHEMA sip TO sip_app_rw, sip_analyst_ro;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA sip TO sip_app_rw;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA sip TO sip_app_rw;
GRANT SELECT ON ALL TABLES IN SCHEMA sip TO sip_analyst_ro;

-- Trigger z modułu 7 zapisuje audyt z prawami backendu: dopisywać wolno, zmieniać i czytać nie.
GRANT USAGE ON SCHEMA audit TO sip_app_rw;
GRANT INSERT ON audit.zmiany TO sip_app_rw;

-- KLUCZOWE: automatyczne nadawanie tych samych praw dla PRZYSZŁYCH tabel tworzonych przez sip_migrator!
ALTER DEFAULT PRIVILEGES FOR ROLE sip_migrator IN SCHEMA sip
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO sip_app_rw;
ALTER DEFAULT PRIVILEGES FOR ROLE sip_migrator IN SCHEMA sip
    GRANT USAGE, SELECT ON SEQUENCES TO sip_app_rw;
ALTER DEFAULT PRIVILEGES FOR ROLE sip_migrator IN SCHEMA sip
    GRANT SELECT ON TABLES TO sip_analyst_ro;
```

Blok `DO $$ ... $$` to jednorazowy fragment PL/pgSQL. Przechodzi po katalogu `pg_class` i przekazuje każdą tabelę i widok nowemu właścicielowi, żeby nie wypisywać ich ręcznie. Działanie ról sprawdzisz przez `SET ROLE sip_app_rw;`: od tej chwili sesja ma tylko jej prawa, więc `DROP TABLE sip.linie` kończy się błędem `must be owner of table linie`, a `DELETE FROM audit.zmiany` błędem `permission denied for table zmiany`. Do swojej roli wracasz przez `RESET ROLE`.

Właścicielem tabel musi być `sip_migrator`, bo tylko właściciel może zmieniać ich strukturę, a schemat utworzył wcześniej administrator. Odebranie `CREATE` w `public` jest od PostgreSQL 15 ustawieniem domyślnym, ale bazy przeniesione ze starszych wersji zachowują stare prawa.

> **Pułapka (brak `ALTER DEFAULT PRIVILEGES`):** `GRANT ... ON ALL TABLES IN SCHEMA sip` działa tylko na tabele, które **już istnieją**. Jeśli nie dodasz `ALTER DEFAULT PRIVILEGES FOR ROLE sip_migrator`, to po migracji dodającej tabelę aplikacja (`sip_app_rw`) dostanie `ERROR: permission denied for table nowa_tabela`.

## 2. Row-Level Security (RLS): żelazna ściana między przewoźnikami

Załóżmy, że z naszego panelu dyspozytorskiego korzystają niezależni przewoźnicy (`przewoznik_id = 1` — autobusy MZA; `przewoznik_id = 2` — Tramwaje Warszawskie). Kod filtruje zapytania przez `WHERE przewoznik_id = $1`, ale jedno pominięte `WHERE` pozwoli przewoźnikowi zobaczyć lub zmienić dane konkurencji.

Mechanizm **Row-Level Security (RLS)** dodaje taki filtr **w samej bazie** do każdego `SELECT`, `UPDATE`, `INSERT` i `DELETE`.

Przykład działa na tabeli `sip.linie`.

Polityka (`CREATE POLICY`) mówi, dla jakiej operacji i roli obowiązuje, a w `USING` zawiera warunek, który baza dokleja do zapytania. Identyfikator przewoźnika polityka czyta z ustawienia `app.przewoznik_id`. To własna zmienna o dowolnej nazwie z kropką, którą aplikacja ustawia na początku transakcji.

```sql
CREATE ROLE app_przewoznik;
GRANT USAGE ON SCHEMA sip TO app_przewoznik;
GRANT SELECT ON sip.linie TO app_przewoznik;
-- Backend może przełączyć się na tę rolę, ale nie dziedziczy jej polityk (PostgreSQL 16+):
GRANT app_przewoznik TO sip_app_rw WITH INHERIT FALSE;

-- 1. Włączamy RLS na tabeli (domyślnie blokuje WSZYSTKIE wiersze, dopóki polityka ich nie dopuści!):
ALTER TABLE sip.linie ENABLE ROW LEVEL SECURITY;

-- 2. Polityka pokazuje wyłącznie linie należące do przewoźnika ustawionego w bieżącej transakcji:
CREATE POLICY pol_linie_przewoznik ON sip.linie
    FOR SELECT TO app_przewoznik
    USING (
        przewoznik_id = nullif(current_setting('app.przewoznik_id', true), '')::bigint
    );

-- 3. Transakcja z aplikacji Go dla zalogowanego dyspozytora Tramwajów Warszawskich (id = 2):
BEGIN;
SET LOCAL ROLE app_przewoznik;
SET LOCAL app.przewoznik_id = '2';

-- Zwróć uwagę: zapytanie NIE MA żadnego WHERE, a mimo to widzi wyłącznie linię tramwajową 9!
SELECT numer, typ, przewoznik_id FROM sip.linie;
COMMIT;
```

Wynik z PostgreSQL 17:

```text
 numer |   typ   | przewoznik_id
-------+---------+---------------
 9     | tramwaj |             2
(1 row)
```

W tabeli są cztery linie, a wróciła jedna, bo tylko tramwaj `9` ma `przewoznik_id = 2`. `SET LOCAL` przełącza rolę i ustawia identyfikator wyłącznie do końca transakcji, więc po `COMMIT` połączenie wraca do stanu sprzed `BEGIN`.

Gdy kod nie ustawi `app.przewoznik_id`, wyrażenie `nullif(current_setting(..., true), '')` da `NULL`, warunek `przewoznik_id = NULL` nie będzie prawdziwy i baza zwróci **0 wierszy** (*fail-closed*) zamiast ujawnić wszystko. W Go zamiast `SET LOCAL app.przewoznik_id = $1`, które nie przyjmuje parametrów, użyj `SELECT set_config('app.przewoznik_id', $1, true)`.

**Włączenie RLS dotyczy wszystkich ról.** `sip_app_rw` z sekcji 1 nie ma w tym przykładzie żadnej polityki, więc po `ENABLE ROW LEVEL SECURITY` zobaczy w `sip.linie` 0 wierszy. Politykę trzeba dodać dla każdej roli, która ma korzystać z tabeli, w tej samej migracji.

> **Pułapka (właściciel tabeli i `BYPASSRLS` omijają polityki):** superużytkownik i role z `BYPASSRLS` **omijają RLS** zawsze, a właściciel tabeli (`sip_migrator`), dopóki nie wykonasz `ALTER TABLE sip.linie FORCE ROW LEVEL SECURITY;`. Aplikacja powinna więc łączyć się rolą, która nie jest właścicielem. Zwykły widok czyta tabele z prawami swojego właściciela, więc też omija polityki; od PostgreSQL 15 zmienia to `CREATE VIEW ... WITH (security_invoker = true)`.
>
> **`SET` bez `LOCAL`** zostaje na połączeniu po oddaniu go do puli i przechodzi do kolejnego żądania, czyli innego przewoźnika. Używaj `SET LOCAL` w transakcji.

## Ćwiczenia

1. **`USING` vs `WITH CHECK` w polityce RLS dla `INSERT`/`UPDATE`:** w polityce RLS dla modyfikacji danych występują dwie klauzule: `USING (...)` oraz `WITH CHECK (...)`. Co sprawdza każda z nich przy `UPDATE` i co się stanie, gdy podasz samo `USING`?
2. **Wydajność RLS:** jak powinien wyglądać indeks na dużej tabeli chronionej polityką `USING (przewoznik_id = ...)`?

<details><summary>Rozwiązania referencyjne</summary>

1. `USING` określa, które istniejące wiersze można odczytać lub zmienić, a **`WITH CHECK`** weryfikuje **nowy stan wiersza po `INSERT` lub `UPDATE`**. Chroni to przed zmianą `przewoznik_id` własnego wiersza na identyfikator innego przewoźnika. Gdy pominiesz `WITH CHECK`, PostgreSQL użyje w jego miejsce warunku z `USING`, więc taka zmiana i tak zostanie odrzucona (`new row violates row-level security policy`). Luka powstaje dopiero przy luźniejszym `WITH CHECK (true)` albo przy kilku politykach, bo wystarczy spełnić jedną z nich. Czytelniej podać oba warunki: `FOR ALL ... USING (warunek) WITH CHECK (warunek)`.
2. Kolumna `przewoznik_id` (lub `tenant_id`) trafia do warunku **każdego** zapytania na tej tabeli, powinna więc być **pierwszą kolumną jej głównych indeksów B-Tree** (np. `(przewoznik_id, id)` / `(przewoznik_id, utworzono_o DESC)`).

</details>

## Ściągawka

| Rola / mechanizm | Uprawnienia i zadanie |
|---|---|
| `sip_migrator` | Właściciel tabel, wykonuje migracje DDL (`CREATE`/`ALTER`/`DROP`) |
| `sip_app_rw` | Rola backendu Go (`SELECT`/`INSERT`/`UPDATE`/`DELETE`, bez DDL) |
| `sip_analyst_ro` | Tylko `SELECT` + krótki `statement_timeout` |
| `ALTER DEFAULT PRIVILEGES FOR ROLE sip_migrator` | Automatyczne prawa dla nowych tabel tworzonych w przyszłych migracjach |
| `ENABLE ROW LEVEL SECURITY` + `CREATE POLICY` | Izolacja wierszy przewoźników wymuszana przez bazę |
| `SET LOCAL app.przewoznik_id = '...'` | Kontekst ustawiony tylko na czas bieżącej transakcji |

## Podsumowanie

1. Nie uruchamiaj produkcyjnego backendu na koncie superużytkownika ani właściciela schematu — rozdzielaj `sip_migrator`, `sip_app_rw` i `sip_analyst_ro`, pamiętając o `ALTER DEFAULT PRIVILEGES`.
2. W systemach obsługujących wielu klientów **Row-Level Security** jest drugim zabezpieczeniem, niezależnym od `WHERE` w kodzie. Nie zastępuje autoryzacji: kto może wykonać dowolny SQL, ustawi też `app.przewoznik_id`.
3. Kontekst sesyjny dla RLS i audytu przekazuj na połączeniach z puli **przez `SET LOCAL` lub `set_config(..., true)` w transakcji**.

<!-- nawigacja -->

---

**Poprzedni moduł:** [7. Funkcje i triggery PL/pgSQL — kiedy warto](07-plpgsql-triggery.md) · **Następny moduł:** [9. Codzienna higiena produkcyjna dla programisty](09-higiena-produkcyjna.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
