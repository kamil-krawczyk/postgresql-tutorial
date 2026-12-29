---
id: "3"
title: "Zdarzenia z bazy: LISTEN/NOTIFY i Outbox"
difficulty: "advanced"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/02-blokady-skip-locked.md"
---

# 3. Zdarzenia z bazy: `LISTEN`/`NOTIFY` i Outbox

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [2. Blokady, deadlocki i bezpieczne wzorce współbieżne](02-blokady-skip-locked.md)
- **Cele nauki:**
  1. Zrozumieć problem podwójnego zapisu (*Dual Write*) między bazą PostgreSQL a światem zewnętrznym (tablicami przystankowymi, WebSocketami, brokerem wiadomości).
  2. Wykorzystywać transakcyjne **`LISTEN` / `NOTIFY`** (`pg_notify`) do powiadomień *push* i unieważniania lokalnego cache'u w Go.
  3. Łączyć **Transactional Outbox** (`sip.outbox` + `SKIP LOCKED`) z `NOTIFY`, który budzi workera.

---

Gdy dyspozytor publikuje pilny komunikat o wypadku na trasie tramwaju `9`, backend musi zrobić dwie rzeczy: zapisać komunikat w tabeli `sip.komunikaty` **oraz** rozesłać go po WebSocketach / MQTT do fizycznych tablic przystankowych na mieście.

Jeśli handler najpierw wykona `COMMIT`, a potem wyśle zdarzenie, proces może się zakończyć między tymi krokami. Komunikat jest w bazie, ale **tablice się o nim nie dowiedzą**. Przy odwrotnej kolejności `COMMIT` może się nie udać i tablice pokażą komunikat, którego w bazie nie ma. To problem podwójnego zapisu (*dual write*): bazy i sieci nie obejmuje jedna transakcja.

Można liczyć na to, że taka awaria się nie zdarzy, albo uruchomić zadanie, które co kilka sekund przegląda tabelę w poszukiwaniu nowości. Pierwsze kończy się zgubionymi zdarzeniami, drugie opóźnieniem i zapytaniami, które zwykle nic nie znajdują. W module poznasz powiadomienia wbudowane w PostgreSQL, sprawdzisz, czego nie gwarantują, i połączysz je z tabelą `outbox` w mechanizm, który nie gubi zdarzeń i reaguje od razu.

## 1. Jak działa `LISTEN` / `NOTIFY` w PostgreSQL?

PostgreSQL ma prosty mechanizm publikacji i subskrypcji, który działa na zwykłym połączeniu z bazą. Nadawca wysyła wiadomość na **kanał** o wybranej nazwie, a dostają ją wszyscy, którzy w tym momencie ten kanał nasłuchują:

- Proces nasłuchujący (np. dedykowane połączenie z `pgxpool.Acquire` w Go wywołujące `conn.WaitForNotification(ctx)`) rejestruje subskrypcję: **`LISTEN sip_zdarzenia;`**.
- Proces zapisujący wywołuje wewnątrz swojej transakcji: **`SELECT pg_notify('sip_zdarzenia', '{"typ":"komunikat","id":1}');`**.

`NOTIFY` **jest transakcyjne**. Jeśli transakcja wywoła `pg_notify(...)`, a potem zrobi `ROLLBACK`, **powiadomienie nie zostanie wysłane**: trafia do słuchaczy dopiero po udanym `COMMIT`.

Najprościej zobaczyć to w jednym oknie `psql`, które nasłuchuje i samo do siebie pisze:

```sql
LISTEN sip_zdarzenia;
SELECT pg_notify('sip_zdarzenia', '{"typ":"komunikat","id":1}');
```

```text
Asynchronous notification "sip_zdarzenia" with payload "{"typ":"komunikat","id":1}" received from server process with PID 4369.
```

`PID` to numer procesu serwera, który obsługuje połączenie nadawcy, więc u ciebie będzie inny. Powtórz `pg_notify` między `BEGIN` i `ROLLBACK`, a żadna wiadomość nie przyjdzie. W drugim oknie `psql` wiadomość pojawi się dopiero po wykonaniu tam dowolnego polecenia, bo `psql` sprawdza powiadomienia tylko przy okazji zapytań. Sterownik w aplikacji czeka na nie cały czas.

Ograniczenia:

1. **Ulotność:** powiadomienie dostają tylko procesy podłączone **w chwili `COMMIT`**. Jeśli worker akurat się restartował, nie dowie się o nim później.
2. **Limit rozmiaru payloadu (`8000 bajtów`):** w `NOTIFY` wysyła się identyfikator lub krótki sygnał, a nie cały dokument.
3. **Wspólna blokada przy `COMMIT`:** transakcje z `NOTIFY` zatwierdzają się po kolei, żeby zachować kolejność powiadomień. Przy bardzo wielu równoległych zapisach staje się to wąskim gardłem; wtedy lepszy jest sam *polling*.

Samo `LISTEN`/`NOTIFY` pasuje więc do **unieważniania cache'u w pamięci instancji Go**: po restarcie cache i tak jest pusty. Po zerwaniu samego połączenia nasłuchującego trzeba go jednak wyczyścić, bo część powiadomień mogła przepaść. Tam, gdzie potrzebna jest gwarancja dostarczenia (*at-least-once delivery*), to **nie wystarcza**.

## 2. Niezawodny duet: Transactional Outbox + `NOTIFY` jako wyzwalacz

Gdy zdarzeń nie wolno zgubić, zapisz je w tej samej transakcji co zmianę, w tabeli **`sip.outbox`** (*outbox*, skrzynka nadawcza). Wysyła je później osobny worker, a **`pg_notify`** tylko go budzi:

```sql
BEGIN;

-- 1. Zapis właściwej zmiany biznesowej
INSERT INTO sip.komunikaty (tresc, linia_id)
VALUES ('Awaria sieci trakcyjnej — tramwaj 9 kierowany na objazd', 3)
RETURNING id; -- załóżmy id = 10

-- 2. Trwały zapis zdarzenia do tabeli sip.outbox W TEJ SAMEJ TRANSAKCJI!
INSERT INTO sip.outbox (typ_zdarzenia, payload)
VALUES (
    'komunikat.opublikowano',
    jsonb_build_object('komunikat_id', 10, 'linia_id', 3)
);

-- 3. Lekki dzwonek budzący workera Go zaraz po COMMIT (zamiast czekania na timer pollingu!)
SELECT pg_notify('outbox_wakeup', 'nowe');

COMMIT;
```

Trzy instrukcje działają razem. Jeśli którakolwiek się nie uda, nie ma ani komunikatu, ani zdarzenia, ani dzwonka. Po `COMMIT` zdarzenie leży w tabeli, dopóki worker nie oznaczy go jako wysłane, nawet gdy dzwonek przepadnie.

Po stronie workera wygląda to tak:

```mermaid
sequenceDiagram
    participant API as Handler Go (API)
    participant PG as PostgreSQL 17
    participant W as Worker Go (Outbox Relay)
    participant EXT as Tablice LED / Broker

    API->>PG: BEGIN -> INSERT komunikaty + INSERT outbox + pg_notify -> COMMIT
    PG-->>W: Natychmiastowy sygnał NOTIFY 'outbox_wakeup'
    W->>PG: UPDATE sip.outbox SET zablokowano_do = now() + 1 min (SKIP LOCKED) -> COMMIT
    W->>EXT: Wyślij zdarzenie (idempotentnie z outbox.id!)
    W->>PG: UPDATE sip.outbox SET wyslano_o = now()
```

- W normalnej pracy worker czeka na `WaitForNotification` i budzi się tuż po `COMMIT`, więc nie musi często odpytywać pustej tabeli.
- Dodatkowo worker ma zapasowy `time.Ticker` (np. co 10 sekund): jeśli przegapi `NOTIFY` podczas restartu lub zerwania sieci, przy następnym cyklu odczyta zaległe rekordy `WHERE wyslano_o IS NULL` z `sip.outbox`.
- Worker bierze zdarzenia w dzierżawę zapytaniem z modułu 2, więc podczas wysyłki nie trzyma transakcji. Zdarzenie, którego odbiorca stale nie przyjmuje, wymaga licznika prób i odłożenia na bok, bo inaczej wraca w każdym cyklu. Wysłane wiersze trzeba też usuwać.

> **Pułapka (`LISTEN` a zewnętrzny PgBouncer w trybie `transaction pooling`):** jeśli przed bazą stoi zewnętrzny pooler połączeń w trybie transakcyjnym (PgBouncer `pool_mode = transaction`), połączenie wraca do wspólnej puli po każdej transakcji i **`LISTEN` przez takie połączenie nie zadziała**. Jedno dedykowane połączenie nasłuchujące `WaitForNotification` w Go łącz bezpośrednio z portem PostgreSQL (lub z pulą w trybie `session`).

## Ćwiczenia

1. **Idempotentność odbiorcy Outboxa:** worker pobrał zdarzenie `outbox.id = 42`, pomyślnie wysłał je do serwera tablic przystankowych, ale ułamek sekundy przed wykonaniem `UPDATE sip.outbox SET wyslano_o = now()` kontener workera został zrestartowany. Co wydarzy się po restarcie i jak odbiorca uniknie podwójnego wyświetlenia/przetworzenia tego samego zdarzenia?
2. **Deduplikacja lawiny `NOTIFY`:** w jednej dużej transakcji importującej rozkład wykonano 5 000 instrukcji `INSERT`, a trigger na każdym wierszu wywołał `SELECT pg_notify('outbox_wakeup', 'nowe')` (z dokładnie takim samym napisem `'nowe'`). Ile powiadomień wyśle PostgreSQL do słuchacza przy `COMMIT`?

<details><summary>Rozwiązania referencyjne</summary>

1. Transakcja Outboxa zapewnia semantykę **co najmniej raz (*at-least-once*)**: po restarcie worker ponownie pobierze `outbox.id = 42` i wyśle je drugi raz. Dlatego w nagłówku lub payloadzie wiadomości wysyłamy unikalny `event_id = outbox.id`, a odbiorca traktuje go jako klucz **idempotentności** i ignoruje duplikat już przetworzonego `event_id`. (Operacja idempotentna daje ten sam efekt wykonana raz i wiele razy).
2. Tylko **jedno**. PostgreSQL łączy identyczne pary `(kanał, payload)` wygenerowane w obrębie tej samej transakcji przed wysłaniem ich przy `COMMIT`. Dlatego do budzenia workera lepiej użyć stałego napisu niż `id` zdarzenia.

</details>

## Ściągawka

| Mechanizm | Trwałość podczas restartu Go | Opóźnienie | Zastosowanie |
|---|---|---|---|
| Samo **`LISTEN` / `NOTIFY`** | Brak (ulotne, limit 8000 B) | Bardzo małe | Odświeżanie lokalnego cache'u RAM, podgląd obecności w UI |
| Sam **Outbox + polling** (`SKIP LOCKED`) | Zdarzenia w bazie | Zależne od interwału | Gwarantowana wysyłka zdarzeń (*at-least-once*) |
| **Outbox + `NOTIFY` + zapasowy ticker** | Zdarzenia w bazie | Bardzo małe | Gwarantowana wysyłka (*at-least-once*) z małym opóźnieniem |

## Podsumowanie

1. Zdarzeń, których nie wolno zgubić, nie wysyłaj obok transakcji: zapisuj je w tabeli `sip.outbox` w tej samej transakcji co zmianę domenową.
2. Używaj `pg_notify` do budzenia workera Outboxa oraz do rozgłaszania unieważnień lokalnego cache'u pomiędzy instancjami backendu Go.
3. Outbox gwarantuje dostarczenie *at-least-once*, więc odbiorca musi być idempotentny względem `outbox.id`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [2. Blokady, deadlocki i bezpieczne wzorce współbieżne](02-blokady-skip-locked.md) · **Następny moduł:** [4. Migracje schematu i bezpieczna ewolucja bazy](04-migracje-zero-downtime.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
