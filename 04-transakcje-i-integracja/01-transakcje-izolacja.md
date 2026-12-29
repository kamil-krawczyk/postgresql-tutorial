---
id: "1"
title: "Transakcje, ACID i poziomy izolacji"
difficulty: "advanced"
section: "04-transakcje-i-integracja"
prerequisites:
  - "03-zaawansowany-sql/09-partycjonowanie.md"
---

# 1. Transakcje, ACID i poziomy izolacji

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** części 1–3 tego tutorialu oraz wspólny schemat [`02-modelowanie/sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql)
- **Cele nauki:**
  1. Zrozumieć, dlaczego dzięki **MVCC** (wielu wersjom wiersza) czytający nie blokują piszących, a piszący nie blokują czytających.
  2. Zobaczyć na dwóch anomaliach (**Lost Update** oraz **Write Skew**), czego **nie** gwarantuje domyślny poziom `READ COMMITTED`.
  3. Wybierać między `READ COMMITTED`, `REPEATABLE READ` (`40001`) oraz `SERIALIZABLE` (`40001`) z pętlą ponowień w Go.

---

Sprzedaż biletu to kilka zapisów: pobranie pieniędzy z portmonetki, dopisanie biletu i zdarzenie dla księgowości. Jeśli proces padnie po pierwszym z nich, pasażer straci pieniądze i nie dostanie biletu. **Transakcja** (`BEGIN ... COMMIT`, a przy rezygnacji `ROLLBACK`) łączy takie zapisy w jedną całość. Jej gwarancje opisuje skrót **ACID**:

- **Atomicity (niepodzielność):** zapisują się wszystkie zmiany albo żadna,
- **Consistency (spójność):** po `COMMIT` dane nadal spełniają więzy zapisane w bazie (`CHECK`, `UNIQUE`, klucze obce); reguł, których baza nie zna, pilnuje twój kod,
- **Isolation (izolacja):** określa, na ile równoległe transakcje widzą nawzajem swoją pracę,
- **Durability (trwałość):** zatwierdzone zmiany przetrwają awarię serwera.

Intuicja z atomowości nie przenosi się na izolację. `BEGIN ... COMMIT` nie gwarantuje, że w trakcie transakcji nikt inny nie zmieni danych: **na domyślnym poziomie `READ COMMITTED` dwa kolejne zapytania mogą zobaczyć różny stan tabeli**. To, przed czym transakcja jest chroniona, określa **poziom izolacji**. Błędy wynikające ze złego poziomu trudno zauważyć w testach, bo wymagają dwóch żądań w tym samym momencie.

## 1. Jak działa MVCC i domyślny poziom `READ COMMITTED`

PostgreSQL opiera się na **MVCC** (*Multi-Version Concurrency Control*): aktualizacja wiersza nie nadpisuje danych w miejscu, lecz dopisuje nową wersję wiersza (*tuple*, krotka). Zwykły `SELECT` czyta wersję, którą powinien widzieć, i nie czeka na trwający `UPDATE`, ani odwrotnie. Odczyt niezatwierdzonych zmian (*dirty read*) nie jest możliwy **na żadnym poziomie izolacji**.

Te wersje można zobaczyć. Każdy wiersz ma ukryte kolumny `ctid` (fizyczne położenie: numer strony i pozycja) oraz `xmin` (numer transakcji, która utworzyła tę wersję). `UPDATE`, który nawet nie zmienia wartości, tworzy nową:

```sql
SELECT ctid, xmin, numer FROM sip.linie WHERE id = 1;
UPDATE sip.linie SET numer = numer WHERE id = 1;
SELECT ctid, xmin, numer FROM sip.linie WHERE id = 1;
```

```text
 ctid  | xmin | numer
-------+------+-------
 (0,1) | 2741 | 175
(1 row)

UPDATE 1
 ctid  | xmin | numer
-------+------+-------
 (0,5) | 2754 | 175
(1 row)
```

Numery będą u ciebie inne, ale zasada ta sama: wiersz zmienił położenie i autora. Stara wersja zostaje w tabeli jako martwa, dopóki nie posprząta jej `VACUUM`.

Różnica między poziomami dotyczy tego, **kiedy powstaje migawka (*snapshot*) widocznych danych**:

- **`READ COMMITTED` (domyślny w PostgreSQL):** każde pojedyncze zapytanie SQL wewnątrz transakcji bierze **nowy snapshot** z chwili startu tego jednego zapytania. Jeśli między twoim pierwszym `SELECT` a drugim `SELECT` (lub `UPDATE`) inna transakcja zrobiła `COMMIT`, drugie zapytanie zobaczy już zmienione dane.

Skutkiem jest anomalia **Lost Update (utracona aktualizacja)**. Dwa doładowania portmonetki biletowej, w których nowe saldo liczy aplikacja:

```text
Transakcja A (doładowanie +20 zł)          Transakcja B (doładowanie +50 zł)
---------------------------------          ---------------------------------
BEGIN;                                     BEGIN;
SELECT saldo FROM konta WHERE id=1; (10)   SELECT saldo FROM konta WHERE id=1; (10)
-- Go liczy: 10 + 20 = 30                  -- Go liczy: 10 + 50 = 60
UPDATE konta SET saldo = 30 WHERE id=1;
COMMIT;
                                           UPDATE konta SET saldo = 60 WHERE id=1;
                                           COMMIT; -- 20 zł z Transakcji A wyparowało!
```

Baza nie ma tu czego wykryć. `UPDATE` transakcji B dostaje gotową liczbę `60` i nie wie, że wynikła ona z salda `10`, które w międzyczasie przestało być aktualne. Żadne z zapytań nie zwraca błędu, więc ślad po problemie zostaje dopiero w raporcie finansowym.

Są dwa sposoby bez podnoszenia poziomu izolacji:

- obliczenie w samym SQL: `UPDATE konta SET saldo = saldo + $1 WHERE id = $2` (na `READ COMMITTED` drugie `UPDATE` poczeka na `COMMIT` pierwszego, ponownie odczyta **nowy** wiersz z `saldo = 30` i wyliczy `80`),
- blokada `SELECT ... FOR UPDATE` lub wersjonowanie optymistyczne (moduł 2).

## 2. `REPEATABLE READ` i anomalia *Write Skew* → `SERIALIZABLE`

- **`REPEATABLE READ` (w PostgreSQL zaimplementowany jako *Snapshot Isolation*):** cała transakcja dostaje **jeden snapshot z chwili pierwszego zapytania**. Wszystkie kolejne `SELECT` widzą ten sam stan danych (przydatne w raportach złożonych z wielu zapytań: `BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;`). Jeśli w tym czasie inna transakcja zmieniła wiersz, który próbujesz zaktualizować, PostgreSQL **nie dopuści do Lost Update** — przerwie twoją transakcję błędem serializacji **`SQLSTATE 40001`** (`could not serialize access due to concurrent update`).

`REPEATABLE READ` nie wykryje anomalii **Write Skew**: dwie transakcje sprawdzają ten sam warunek, a potem zmieniają *różne* wiersze.
Przykładowa reguła: *„na nocnej zmianie w centrum sterowania SIP musi pozostać na dyżurze co najmniej 1 dyspozytor”*. Na dyżurze są Anna i Piotr. W tej samej chwili oboje klikają „Zwolnij mnie z dyżuru”:

Żeby powtórzyć to u siebie, utwórz tabelę dyżurów i otwórz dwa okna `psql`. Instrukcje z następnego bloku wpisuj na przemian, po jednej w każdym oknie:

```sql
CREATE TABLE dyzury (dyspozytor text PRIMARY KEY, zmiana text NOT NULL, aktywny boolean NOT NULL);
INSERT INTO dyzury VALUES ('Anna', 'noc', true), ('Piotr', 'noc', true);
```

```sql
-- Zarówno transakcja Anny, jak i transakcja Piotra na REPEATABLE READ:
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ;

SELECT count(*) FROM dyzury WHERE zmiana = 'noc' AND aktywny = true;
-- Obie transakcje widzą swój snapshot: count = 2 (czyli "bezpiecznie, mogę zejść!")

-- Anna aktualizuje SWÓJ wiersz, a Piotr SWÓJ — brak konfliktu na tym samym wierszu!
UPDATE dyzury SET aktywny = false WHERE dyspozytor = 'Anna';  -- (w T2: 'Piotr')
COMMIT; -- Na REPEATABLE READ OBIE przejdą, zostawiając 0 dyspozytorów na zmianie!
```

- **`SERIALIZABLE` (*Serializable Snapshot Isolation*, SSI):** śledzi, jakie warunki (**predykaty**, np. `zmiana = 'noc' AND aktywny`) czytała każda transakcja i czy zapis innej zmienił ich wynik. W powyższym scenariuszu *Write Skew* pierwsza transakcja przejdzie, a druga zostanie przerwana przy zapisie lub dopiero przy `COMMIT` kodem **`SQLSTATE 40001`** (`could not serialize access due to read/write dependencies among transactions`). Po ponowieniu druga transakcja zobaczy już `count = 1` i odmówi zejścia z dyżuru. Ochrona działa tylko między transakcjami `SERIALIZABLE`: jeśli część kodu zmienia te same dane na niższym poziomie, reguła znów może zostać złamana. Śledzenie zależności kosztuje pamięć, a przy przeglądaniu całych tabel powoduje fałszywe konflikty.

## 3. Żelazne zasady pracy z transakcjami w aplikacjach Go

Otwarta transakcja zajmuje zasoby, których nie widać w kodzie: połączenie z puli, blokady i snapshot. Zasady poniżej skracają czas, przez który je trzyma, i mówią, co zrobić, gdy baza ją przerwie.

1. **Nie wykonuj wywołań sieciowych (HTTP, gRPC, wysyłki e-maili) wewnątrz otwartej transakcji SQL.** Dopóki czekasz na odpowiedź, transakcja trzyma blokady wierszy i połączenie z `pgxpool`, a jej snapshot może wstrzymywać usuwanie martwych wierszy przez `VACUUM`.
2. **Ustaw limity czasu** na roli aplikacyjnej lub w sesji, np. `idle_in_transaction_session_timeout = '15s'` (zrywa połączenie, które czeka bezczynnie w otwartej transakcji) oraz `statement_timeout = '5s'` (przerywa pojedyncze zapytanie). Migracje i raporty potrzebują osobnej roli z dłuższym limitem.
3. **Na poziomach `REPEATABLE READ` i `SERIALIZABLE` ponawiaj całą transakcję po `SQLSTATE 40001`.** Ten błąd oznacza „powtórz na nowym snapshocie”, a nie awarię. Ogranicz liczbę prób i dodaj krótką, losową przerwę, bo ponowione od razu transakcje znów wejdą w konflikt. Gotową taką pętlę w Go pokazuje [moduł 6](06-integracja-go-pgx-sqlc.md).

## Ćwiczenia

1. **Dobór izolacji do 3 przypadków:** jaki poziom izolacji (i tryb) wybierzesz dla: (a) wygenerowania kwartalnego raportu finansowego czytającego 6 powiązanych tabel, które są w tle modyfikowane przez bieżącą sprzedaż, (b) przypisania ostatniego sprawnego autobusu rezerwowego do kursu awaryjnego przy złożonym warunku obejmującym kilka tabel bez jednego wspólnego wiersza rodzica, (c) zwykłego `INSERT` nowej próbki GPS?
2. **Dlaczego retry musi powtarzać cały blok od `BEGIN`?** Kod łapie błąd `40001` na ostatnim `UPDATE` w transakcji `SERIALIZABLE` i ponawia tylko sam `UPDATE`. Dlaczego to błędne (i nie zadziała)?

<details><summary>Rozwiązania referencyjne</summary>

1. (a) `BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;`: raport nie blokuje zapisów, a wszystkie 6 tabel widzi w stanie z tej samej chwili.
   (b) `SERIALIZABLE` z pętlą retry na `40001` (lub jawna blokada na wspólnym wierszu koordynującym w `READ COMMITTED`).
   (c) Domyślny `READ COMMITTED`.
2. Po jakimkolwiek błędzie SQL otwarta transakcja w PostgreSQL przechodzi w stan przerwany (`current transaction is aborted, commands ignored until end of transaction block`), a ponadto decyzja biznesowa w Go została podjęta na podstawie **nieaktualnego już `SELECT`-a**. Ponowienie musi wykonać `ROLLBACK`, rozpocząć nowe `BEGIN`, ponownie odczytać aktualny stan danych, przeliczyć regułę biznesową w Go i dopiero zapisać wynik.

</details>

## Ściągawka

| Poziom izolacji w PostgreSQL | Snapshot | Czy chroni przed Lost Update? | Czy chroni przed Write Skew? | Czy wymaga retry `40001`? |
|---|---|---|---|---|
| **`READ COMMITTED`** (domyślny) | Nowy dla każdego zapytania | **Nie** (wymaga atomowego `SET x=x+1`, `FOR UPDATE` lub wersji) | Nie | Nie (chyba że wystąpi deadlock `40P01`) |
| **`REPEATABLE READ`** | Jeden od 1. zapytania transakcji | **Tak** (przerywa kodem `40001`) | Nie | **Tak** (przy zapisach) |
| **`SERIALIZABLE`** | Jeden + śledzenie zależności SSI | **Tak** | **Tak** (przerywa kodem `40001`) | **Tak**  |

## Podsumowanie

1. Na domyślnym `READ COMMITTED` sekwencja `SELECT → obliczenia w Go → UPDATE` jest podatna na *Lost Update* — stosuj atomowe wyrażenia SQL lub mechanizmy blokad z modułu 2.
2. Używaj `REPEATABLE READ READ ONLY` dla wielozapytaniowych raportów i eksportów, a `SERIALIZABLE` (+ retry `40001`) dla złożonych niezmienników wielowierszowych narażonych na *Write Skew*.
3. Trzymaj transakcje krótkie i nie wykonuj w ich trakcie wywołań HTTP do zewnętrznych usług.

<!-- nawigacja -->

---

**Poprzednia część:** [3. Zaawansowany SQL, indeksy i wydajność](../03-zaawansowany-sql/09-partycjonowanie.md) · **Następny moduł:** [2. Blokady, deadlocki i bezpieczne wzorce współbieżne](02-blokady-skip-locked.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
