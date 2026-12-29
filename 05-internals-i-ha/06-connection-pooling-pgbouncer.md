---
id: "6"
title: "Connection Pooling: PgBouncer i integracja z Go"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/05-diagnostyka-na-zywo.md"
  - "04-transakcje-i-integracja/06-integracja-go-pgx-sqlc.md"
---

# 6. Connection Pooling: PgBouncer i integracja z Go

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [5. Diagnostyka incydentów na żywo](05-diagnostyka-na-zywo.md) oraz [6. Współpraca aplikacji (Go) z PostgreSQL](../04-transakcje-i-integracja/06-integracja-go-pgx-sqlc.md)
- **Cele nauki:**
  1. Zrozumieć, dlaczego tysiąc bezpośrednich połączeń spowalnia PostgreSQL i jak dobrać rozmiar puli serwerowej.
  2. Rozróżniać tryby **PgBouncer** (*session*, *transaction* i *statement pooling*) i wiedzieć, które funkcje PostgreSQL nie działają w trybie *transaction*.
  3. Skonfigurować **`pgxpool`** w Go do pracy za PgBouncerem (`QueryExecMode`, *prepared statements*, `LISTEN`/`NOTIFY` oraz `SET LOCAL` z RLS).

---

Gdy aplikacja dostaje błąd `too many clients already`, pierwszym pomysłem bywa podniesienie `max_connections` ze 100 na 2000. Błąd zniknie, ale każde połączenie PostgreSQL to osobny proces. Gdy aktywnych są tysiące, coraz więcej czasu zajmuje przełączanie między nimi i rywalizacja o wewnętrzne blokady `LWLock` (`ProcArray`, `LockManager`). Lepiej wstawić przed bazą program, który współdzieli mało połączeń między wielu klientów (*pooler*).

Pooler nie jest jednak przezroczysty. Po jego włączeniu potrafią pojawić się błędy o nieistniejących przygotowanych zapytaniach, powiadomienia `NOTIFY` przestają dochodzić, a ustawienie sesji przechodzi do żądania innego klienta. Wszystkie te objawy mają jedno źródło: kolejne transakcje tego samego klienta mogą trafić na różne połączenia z bazą. W module dobierzesz rozmiar puli, porównasz tryby PgBouncera i skonfigurujesz `pgx` tak, żeby aplikacja nie polegała na stanie sesji. Zobaczysz też, które limity PgBouncer liczy osobno dla każdej roli i dlaczego sam może stać się punktem awarii.

## 1. Jak to działa: koszt połączenia i wzór na rozmiar puli

Każde połączenie do PostgreSQL to osobny proces systemu operacyjnego (backend), własna pamięć katalogów systemowych i pamięć podręczna planów (zwykle kilka–kilkanaście MB na sesję) oraz kolejny wpis w tablicach, które przegląda tworzenie snapshotu MVCC. (Od PostgreSQL 14 bezczynne połączenia kosztują przy tym znacznie mniej niż wcześniej).

```mermaid
flowchart LR
    G1["Instancja Go 1 (pgxpool: 50)"] --> PGB["PgBouncer (transaction pooling)"]
    G2["Instancja Go 2 (pgxpool: 50)"] --> PGB
    G3["Instancja Go 3 (pgxpool: 50)"] --> PGB
    PGB -->|"default_pool_size = 20"| PG["PostgreSQL 17 (4-8 vCPU)"]
```

Punkt startowy dla liczby połączeń do bazy dla obciążeń OLTP na dyskach NVMe to zazwyczaj **`2 × liczba rdzeni CPU` do `4 × liczba rdzeni CPU`** (np. `16–32` połączenia serwerowe na maszynie 8 vCPU). Potem zmierz: jeśli klienci czekają na połączenie, a baza ma wolny procesor, zwiększ pulę. Przed PgBouncerem mogą stać tysiące połączeń z usług i workerów.

## 2. Tryby PgBouncer: *session* vs *transaction* vs *statement*

PgBouncer to mały, jednowątkowy pośrednik połączeń. Aplikacja łączy się z nim tak, jak łączyłaby się z PostgreSQL (zwykle na porcie 6432), a on utrzymuje własne, nieliczne połączenia do bazy i przydziela je klientom na zmianę. O tym, kiedy oddaje połączenie innemu klientowi, decyduje `pool_mode`:

| Tryb (`pool_mode`) | Kiedy połączenie wraca do puli? | Zalety | Czego NIE wolno używać |
|---|---|---|---|
| `session` | Dopiero po rozłączeniu klienta | Działają wszystkie funkcje PostgreSQL | Nie rozwiązuje problemu 1000 bezczynnych połączeń z aplikacji |
| `transaction` *(zalecany)* | Po `COMMIT` / `ROLLBACK` | Mało połączeń do bazy (1000 klientów → 20 backendów PG) | `SET` (sesyjne), `LISTEN/NOTIFY`, sesyjne *advisory locks*, `TEMP TABLE` poza transakcją, niezarządzane *prepared statements* |
| `statement` | Po każdym pojedynczym zapytaniu | Najmniej połączeń do bazy | Zabronione są wielozapytaniowe transakcje `BEGIN ... COMMIT` (nie nadaje się dla zwykłego OLTP) |

Przykładowy plik konfiguracyjny `pgbouncer.ini` dla kontenera obok `postgres:17`:

```ini
[databases]
sip = host=pg-primary port=5432 dbname=postgres

[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
auth_type = scram-sha-256
auth_file = /etc/pgbouncer/userlist.txt
pool_mode = transaction
max_client_conn = 1000
default_pool_size = 20
reserve_pool_size = 5
reserve_pool_timeout = 3
server_reset_query = DISCARD ALL
# Od wersji 1.21 PgBouncer obsługuje cache prepared statements po stronie poolera:
max_prepared_statements = 200
```

`default_pool_size` dotyczy pary użytkownik–baza, a nie całego PgBouncera: trzy role aplikacyjne to do 60 połączeń. Dwie instancje PgBouncera znów podwajają tę liczbę. Pojedynczy PgBouncer jest z kolei punktem awarii. Limit dla całej bazy ustawia `max_db_connections`.

`server_reset_query` sprząta stan sesji przed oddaniem połączenia innemu klientowi, ale w trybie `transaction` domyślnie **nie jest wykonywane**. Nie licz więc na to, że wyczyści `SET` zostawiony przez aplikację.

## 3. Pułapki w Go (`pgx/v5`) i jak je rozwiązać

*Prepared statement* to zapytanie przeanalizowane raz i zapisane na serwerze pod nazwą, żeby kolejne wywołania przesyłały tylko parametry. Ta nazwa istnieje wyłącznie w sesji, która ją utworzyła. Domyślnie `pgx/v5` automatycznie przygotowuje (*prepare*) i cachuje zapytania na poziomie połączenia TCP (`QueryExecModeCacheStatement`). Gdy między Go a PostgreSQL stoi PgBouncer w trybie **`transaction`** (w wersji starszej niż 1.21 lub z `max_prepared_statements = 0`), kolejna transakcja z tego samego połączenia klienta może trafić na **inny** backend PostgreSQL, który tej nazwy nie zna albo ma już pod nią inne zapytanie. Pojawia się wtedy błąd:

```text
ERROR: prepared statement "stmtcache_..." already exists (SQLSTATE 42P05)
```
lub:
```text
ERROR: prepared statement "stmtcache_..." does not exist (SQLSTATE 26000)
```

Są dwa rozwiązania:
1. **PgBouncer 1.21+ z `max_prepared_statements > 0`:** PgBouncer sam mapuje protokołowe *prepared statements* między klientem a backendem. Od wersji 1.24 parametr ma domyślnie wartość `200`, więc obsługa jest włączona bez dodatkowej konfiguracji.
2. **Konfiguracja `pgx` niezależna od wersji poolera:** ustaw `DefaultQueryExecMode = pgx.QueryExecModeCacheDescribe` (albo `pgx.QueryExecModeExec`), która przesyła parametry osobno, ale nie tworzy na serwerze nazwanych *prepared statements*. Baza planuje wtedy każde zapytanie od nowa, a `CacheDescribe` pamięta typy kolumn, więc po zmianie schematu pierwsze wywołanie zapamiętanego zapytania na danym połączeniu może zwrócić błąd.

Poniżej konfiguracja `pgxpool` w Go do pracy za PgBouncerem oraz przekazywanie kontekstu RLS za pomocą **`SET LOCAL`** (obowiązuje do końca bieżącej transakcji):

```go
package main

import (
	"context"
	"fmt"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

func newPool(ctx context.Context, dsn string) (*pgxpool.Pool, error) {
	cfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, err
	}
	// Bezpieczny tryb pod PgBouncer w trybie transaction pooling:
	cfg.ConnConfig.DefaultQueryExecMode = pgx.QueryExecModeCacheDescribe
	cfg.MaxConns = 50
	cfg.MinConns = 5
	return pgxpool.NewWithConfig(ctx, cfg)
}

func listaLiniiPrzewoznika(ctx context.Context, pool *pgxpool.Pool, przewoznikID int64) ([]string, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	// Polityka RLS dotyczy roli app_przewoznik, a sip_app_rw jej nie dziedziczy.
	if _, err := tx.Exec(ctx, "SET LOCAL ROLE app_przewoznik"); err != nil {
		return nil, err
	}

	// ZAWSZE SET LOCAL (lub set_config(..., true)) wewnątrz transakcji!
	// Zwykłe SET wyciekłoby do kolejnego klienta na tym samym backendzie PG!
	if _, err := tx.Exec(ctx, "SELECT set_config('app.przewoznik_id', $1, true)", fmt.Sprint(przewoznikID)); err != nil {
		return nil, err
	}

	rows, err := tx.Query(ctx, "SELECT numer FROM sip.linie ORDER BY numer")
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var wynik []string
	for rows.Next() {
		var numer string
		if err := rows.Scan(&numer); err != nil {
			return nil, err
		}
		wynik = append(wynik, numer)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return wynik, tx.Commit(ctx)
}
```

Funkcja `listaLiniiPrzewoznika` otwiera transakcję, przełącza ją na rolę `app_przewoznik`, ustawia identyfikator przewoźnika (`set_config` z trzecim argumentem `true` działa jak `SET LOCAL`) i dopiero potem pyta o linie. Zapytanie nie ma `WHERE`, bo filtruje polityka RLS z modułu 8 części 4. Ta polityka dotyczy tylko roli `app_przewoznik`, a `sip_app_rw` jej nie dziedziczy (`WITH INHERIT FALSE`), więc bez `SET LOCAL ROLE` zapytanie zwróciłoby 0 wierszy i żadnego błędu. Rola i ustawienie obowiązują do `COMMIT` lub `Rollback`, więc znikają, zanim PgBouncer przekaże połączenie komuś innemu.

> **Pułapka (`LISTEN`/`NOTIFY` za PgBouncerem):** Komendy `LISTEN` wymagają trwałego stanu sesji i **nie działają** w trybie `transaction pooling`. Dla aplikacji Go korzystającej z `LISTEN`/`NOTIFY` (moduł 3 części 4) utrzymuj **osobne, pojedyncze połączenie bezpośrednie** (lub osobną pulę PgBouncer w trybie `session`) tylko do nasłuchiwania.

## Ćwiczenia

1. Dlaczego użycie `SET app.przewoznik_id = '1'` zamiast `SET LOCAL` (lub `set_config(..., true)`) za PgBouncerem w trybie `transaction` jest luką bezpieczeństwa?
2. Masz 10 replik serwisu Go, każda z `pgxpool.MaxConns = 40`, łączących się do bazy 4 vCPU. Jak ustawisz PgBouncer i co sprawdzisz w Go?

<details><summary>Rozwiązania referencyjne</summary>

1. W trybie `transaction pooling` po zakończeniu transakcji backend PostgreSQL wraca do puli **bez wywoływania `DISCARD ALL`** (ponieważ sesja serwerowa żyje dalej). Zmienna ustawiona przez sesyjne `SET` zostaje na tym backendzie i kolejna transakcja **innego użytkownika / innego przewoźnika** odziedziczy cudzy `app.przewoznik_id`, omijając izolację RLS. `SET LOCAL` (trzeci argument `true` w `set_config`) powoduje wyczyszczenie zmiennej przy `COMMIT` i `ROLLBACK`.
2. PgBouncer ustawiasz w `pool_mode = transaction` z `max_client_conn = 500` (pokrywa `10 × 40 = 400` połączeń klientów z zapasem) oraz `default_pool_size = 16` (4× liczba vCPU). W Go weryfikujesz: (1) `DefaultQueryExecMode = pgx.QueryExecModeCacheDescribe` (lub PgBouncer 1.21+ z `max_prepared_statements > 0`) oraz (2) że wszelkie `LISTEN/NOTIFY` idą osobnym bezpośrednim połączeniem, a ustawienia RLS używają `SET LOCAL`.

</details>

## Ściągawka

| Zagadnienie | Zalecana praktyka |
|---|---|
| `default_pool_size` w PgBouncer | Punkt startowy `2–4 × liczba vCPU` serwera bazy |
| `pool_mode` | `transaction` dla zwykłego ruchu OLTP; osobna pula `session` lub bezpośrednie łącze dla `LISTEN/NOTIFY` |
| `pgx/v5` + `transaction pooling` | `pgx.QueryExecModeCacheDescribe` albo PgBouncer 1.21+ z `max_prepared_statements` |
| RLS za poolerem | `SET LOCAL` lub `set_config('...', $1, true)` wewnątrz `BEGIN ... COMMIT` |
| Monitoring poolera | Połącz się z bazą administracyjną `pgbouncer` i wykonaj `SHOW POOLS;` oraz `SHOW STATS;` |

## Podsumowanie

1. Zwiększanie `max_connections` do tysięcy spowalnia PostgreSQL; zamiast tego postaw przed bazą PgBouncer w trybie `transaction pooling`.
2. W `pgx/v5` unikniesz błędów `prepared statement already exists`, konfigurując `QueryExecModeCacheDescribe` lub obsługę *prepared statements* w PgBouncerze 1.21+.
3. W trybie *transaction* każda zmienna kontekstowa (np. dla RLS) musi mieć zasięg transakcji (`SET LOCAL`), a `LISTEN/NOTIFY` wymaga osobnego połączenia.

<!-- nawigacja -->

---

**Poprzedni moduł:** [5. Diagnostyka incydentów na żywo](05-diagnostyka-na-zywo.md) · **Następny moduł:** [7. Replikacja strumieniowa, logiczna i CDC](07-replikacja-streaming-logical.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
