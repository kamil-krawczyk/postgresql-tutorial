---
id: "6"
title: "Współpraca aplikacji (Go) z PostgreSQL"
difficulty: "advanced"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/05-testowanie-generate-series.md"
---

# 6. Współpraca aplikacji (Go) z PostgreSQL

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [5. Testowanie schematu, zapytań i realistyczne dane](05-testowanie-generate-series.md)
- **Cele nauki:**
  1. Konfigurować pulę połączeń **`pgxpool` (`jackc/pgx/v5`)** i rozumieć, dlaczego `MaxConns = 500` dławi bazę zamiast ją przyspieszać.
  2. Stosować zapytania parametryzowane (`$1, $2`), typowany generator **`sqlc`** oraz masowy strumieniowy zapis **`CopyFrom`**.
  3. Tłumaczyć pięcioznakowe kody **`SQLSTATE`** (`*pgconn.PgError`) na błędy domenowe w warstwie repozytorium.

---

Przy jednym użytkowniku prawie każdy sposób korzystania z bazy działa. Kłopoty pojawiają się pod ruchem i przy błędach: setki połączeń z puli przeciążają serwer, napis sklejony z danych użytkownika otwiera drogę do SQL Injection, a powtórzony klucz kończy się odpowiedzią `500`, choć klient powinien dostać `409`. W module przejdziesz przez te miejsca po kolei: rozmiar puli, przekazywanie parametrów i hurtowy zapis, a na końcu tłumaczenie kodów błędów PostgreSQL na błędy domenowe wraz z pętlą ponowień.

Ten moduł używa sterownika **`github.com/jackc/pgx/v5`** (`pgxpool`) i generatora **`sqlc`**. Piszesz zwykły SQL, a `sqlc` porównuje go ze schematem i generuje funkcje Go z typami parametrów i wyników. Literówka w nazwie kolumny wychodzi więc przy generowaniu, a nie w czasie działania. Słabszą stroną są zapytania składane dynamicznie, np. z opcjonalnymi filtrami: te łatwiej napisać na samym `pgx`.

Wejściem dla `sqlc` są schemat i plik z zapytaniami. Komentarz nad zapytaniem nadaje nazwę funkcji i mówi, ile wierszy zwraca (`:one`, `:many`, `:exec`):

```sql
-- name: PrzystanekPoKodzie :one
SELECT id, kod, nazwa FROM sip.przystanki WHERE kod = $1;
```

Po `sqlc generate` powstaje zwykły kod Go, który możesz przeczytać. Dla tego zapytania `sqlc` 1.31 tworzy między innymi:

```go nocheck
type PrzystanekPoKodzieRow struct {
	ID    int64
	Kod   string
	Nazwa string
}

func (q *Queries) PrzystanekPoKodzie(ctx context.Context, kod string) (PrzystanekPoKodzieRow, error) {
	row := q.db.QueryRow(ctx, przystanekPoKodzie, kod)
	var i PrzystanekPoKodzieRow
	err := row.Scan(&i.ID, &i.Kod, &i.Nazwa)
	return i, err
}
```

Typ parametru i pól wynika ze schematu, więc po zmianie kolumny i ponownym generowaniu kompilator wskaże miejsca do poprawienia.

## 1. Strojenie puli `pgxpool` i ochrona przed SQL Injection

Otwarcie połączenia z bazą kosztuje (sieć, uwierzytelnienie, start procesu), więc aplikacja nie robi tego przy każdym żądaniu. **Pula połączeń** trzyma kilka otwartych i wypożycza je na czas zapytania lub transakcji. Pula nie powinna być duża, bo każde połączenie w PostgreSQL to osobny proces systemowy na serwerze bazy danych zużywający pamięć RAM i rywalizujący o blokady w pamięci współdzielonej.

> **Pułapka (zbyt duże `MaxConns` zmniejsza przepustowość PostgreSQL):** 10 instancji usługi z `MaxConns = 100` może otworzyć **1 000 połączeń** do bazy z 8 rdzeniami. Procesor wykona naraz tylko 8 zapytań; pozostałe rywalizują o czas procesora i wewnętrzne blokady, a domyślne `max_connections = 100` i tak odrzuci większość. Praktyczna formuła startowa dla łącznej liczby aktywnych połączeń do jednego węzła PostgreSQL to ok. **`(liczba_rdzeni_CPU × 2..4)`** (np. 16–32 na całą aplikację, lub PgBouncer przed bazą przy dziesiątkach instancji).

Przykładowa konfiguracja `pgxpool`:

- `MaxConns`: dopasowany do budżetu połączeń instancji (liczba połączeń, które może przyjąć baza, podzielona przez maksymalną liczbę instancji, z zapasem na wdrożenie, gdy działają obie wersje),
- `MaxConnLifetime` + `MaxConnLifetimeJitter`: np. `30 * time.Minute` (+ jitter `3m`), żeby połączenia nie odnawiały się wszystkie naraz,
- `MaxConnIdleTime`: np. `5 * time.Minute`.

Przy samych zapytaniach pamiętaj o dwóch rzeczach:

- **Przekazuj `ctx` z limitem czasu do każdego `Query` / `QueryRow` / `Exec`** i nie sklejaj danych użytkownika z zapytaniem przez `fmt.Sprintf`. Wartości parametrów **`$1, $2`** są przesyłane oddzielnie od tekstu SQL, więc baza nie potraktuje ich jako kodu. Różnicę widać na wartości `x' OR '1'='1` przysłanej zamiast kodu przystanku. Przekazana jako parametr jest po prostu kodem, którego nikt nie ma, i zapytanie zwraca 0 wierszy. Wklejona do tekstu zapytania domyka apostrof i dopisuje warunek zawsze prawdziwy, więc baza zwraca **wszystkie** przystanki. To jest **SQL Injection**: dane od użytkownika stają się częścią polecenia. Parametrem nie może być nazwa kolumny ani kierunek sortowania: te wybieraj z listy dozwolonych wartości w kodzie.
- Do hurtowego wstawiania tysięcy punktów trasy lub pomiarów GPS używaj protokołu `COPY` przez **`pool.CopyFrom(...)`**. Unika osobnej wymiany sieciowej dla każdego wiersza. `COPY` nie obsługuje `ON CONFLICT`, a jeden błędny wiersz przerywa całość; gdy potrzebujesz upsertu, załaduj dane do tabeli tymczasowej i przenieś je przez `INSERT ... SELECT`.

`CopyFrom` wygląda tak. Podajesz tabelę, listę kolumn i funkcję zwracającą kolejne wiersze:

```go nocheck
type Pomiar struct {
	PojazdID, LiniaID int64
	Czas              time.Time
	OpoznienieSec     int32
}

func zapiszPomiary(ctx context.Context, pool *pgxpool.Pool, pomiary []Pomiar) (int64, error) {
	return pool.CopyFrom(ctx,
		pgx.Identifier{"sip", "pozycje_pojazdow"},
		[]string{"pojazd_id", "linia_id", "zarejestrowano_o", "opoznienie_sec"},
		pgx.CopyFromSlice(len(pomiary), func(i int) ([]any, error) {
			p := pomiary[i]
			return []any{p.PojazdID, p.LiniaID, p.Czas, p.OpoznienieSec}, nil
		}),
	)
}
```

Gdy w paczce 1000 pomiarów jeden ma datę, dla której nie ma partycji, `CopyFrom` zwraca błąd i nie zapisuje żadnego z nich. Kod tego błędu to `23514`, ten sam co dla naruszonego `CHECK`, więc brak partycji (błąd po stronie serwera) nie powinien trafić do użytkownika jako „niepoprawne dane”.

## 2. Mapowanie kodów `SQLSTATE` i pętla retry dla transakcji `40001`

Warstwa HTTP i logika domenowa nie powinny zależeć od błędów sterownika `*pgconn.PgError` ani zgadywać treści błędu przez `strings.Contains(err.Error(), "duplicate")`. Treść komunikatu zależy od wersji i języka serwera, a stabilne są 5-znakowe kody **`SQLSTATE`** (w `pgx/v5` odczytujesz pole `pgErr.Code` po `errors.As(err, &pgErr)`):

| Kod `SQLSTATE` | Znaczenie w PostgreSQL | Typowe mapowanie w domenie / HTTP |
|---|---|---|
| **`23505`** | `unique_violation` (`UNIQUE` / `PRIMARY KEY`) | `ErrConflict` → `409 Conflict` |
| **`23503`** | `foreign_key_violation` (brak rodzica / dzieci blokują `DELETE`) | `ErrInvalidReference` → `400` / `409` |
| **`23514`** | `check_violation` (`CHECK`, np. `num_nonnulls`) | `ErrValidation` → `422 Unprocessable Entity` |
| **`23P01`** | `exclusion_violation` (`EXCLUDE USING gist` — nałożenie dat) | `ErrScheduleOverlap` → `409 Conflict` |
| **`40001`** | `serialization_failure` (`REPEATABLE READ` / `SERIALIZABLE`) | **Ponowienie całej transakcji** |
| **`40P01`** | `deadlock_detected` | Napraw porządek `ORDER BY id` + opcjonalny retry |

Mapowanie `SQLSTATE` i funkcja ponawiająca transakcję po `40001` lub `40P01`:

```go
// plik: sqlstate_test.go
package main

import (
	"context"
	"errors"
	"fmt"
	"math/rand/v2"
	"testing"
	"time"
)

var (
	ErrConflict         = errors.New("konflikt unikalności")
	ErrInvalidReference = errors.New("nieprawidłowe odniesienie klucza obcego")
	ErrValidation       = errors.New("dane naruszają regułę CHECK")
	ErrScheduleOverlap  = errors.New("nakładające się okresy rozkładu")
	ErrRetryTransaction = errors.New("błąd serializacji — ponów transakcję")
)

// SQLStateCoder odpowiada interfejsowi błędów zwracanych m.in. przez *pgconn.PgError (metoda SQLState() string).
type SQLStateCoder interface {
	SQLState() string
}

func mapDBError(err error) error {
	if err == nil {
		return nil
	}
	var pgErr SQLStateCoder
	if !errors.As(err, &pgErr) {
		return err
	}
	var domenowy error
	switch pgErr.SQLState() {
	case "23505":
		domenowy = ErrConflict
	case "23503":
		domenowy = ErrInvalidReference
	case "23514":
		domenowy = ErrValidation
	case "23P01":
		domenowy = ErrScheduleOverlap
	case "40001", "40P01":
		domenowy = ErrRetryTransaction
	default:
		return fmt.Errorf("błąd bazy SQLSTATE %s: %w", pgErr.SQLState(), err)
	}
	return fmt.Errorf("%w: %w", domenowy, err) // oryginał zostaje, np. dla nazwy więzu
}

// runWithTxRetry ponawia całą transakcję: fn obejmuje Begin, zapytania i Commit.
func runWithTxRetry(ctx context.Context, maxAttempts int, fn func(context.Context) error) error {
	var lastErr error
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if attempt > 1 { // losowa przerwa, żeby transakcje nie zderzyły się ponownie
			select {
			case <-time.After(rand.N(time.Duration(attempt) * 20 * time.Millisecond)):
			case <-ctx.Done():
				return ctx.Err()
			}
		}
		err := mapDBError(fn(ctx))
		if err == nil {
			return nil
		}
		if !errors.Is(err, ErrRetryTransaction) {
			return err
		}
		lastErr = err
	}
	return lastErr
}

type fakePgError struct{ code string }

func (e fakePgError) Error() string    { return "pg error " + e.code }
func (e fakePgError) SQLState() string { return e.code }

func TestMapSQLStateAndRetry(t *testing.T) {
	if !errors.Is(mapDBError(fakePgError{"23P01"}), ErrScheduleOverlap) {
		t.Fatal("oczekiwano ErrScheduleOverlap dla 23P01")
	}
	var oryginal fakePgError
	if err := mapDBError(fakePgError{"23514"}); !errors.Is(err, ErrValidation) || !errors.As(err, &oryginal) {
		t.Fatalf("oczekiwano ErrValidation z zachowanym oryginałem, otrzymano %v", err)
	}

	proby := 0
	err := runWithTxRetry(context.Background(), 3, func(ctx context.Context) error {
		proby++
		if proby < 3 {
			return fakePgError{"40001"}
		}
		return nil
	})
	if err != nil || proby != 3 {
		t.Fatalf("oczekiwano sukcesu w 3. próbie, proby=%d err=%v", proby, err)
	}
}
```

```console
$ go test -v -race -run TestMapSQLStateAndRetry .
=== RUN   TestMapSQLStateAndRetry
--- PASS: TestMapSQLStateAndRetry (0.00s)
```

`mapDBError` opakowuje oba błędy. Warstwa domenowa sprawdza `errors.Is(err, ErrConflict)`, a repozytorium nadal może odczytać z `*pgconn.PgError` pole `ConstraintName`, gdy tabela ma dwa `UNIQUE`.

Funkcja przekazana do `runWithTxRetry` musi obejmować także `Commit`, bo `40001` może pojawić się dopiero wtedy. Z prawdziwą pulą wygląda to tak:

```go nocheck
func wTransakcji(ctx context.Context, pool *pgxpool.Pool, fn func(context.Context, pgx.Tx) error) error {
	return runWithTxRetry(ctx, 3, func(ctx context.Context) error {
		tx, err := pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.Serializable})
		if err != nil {
			return err
		}
		defer func() {
			rCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
			defer cancel()
			_ = tx.Rollback(rCtx)
		}()
		if err := fn(ctx, tx); err != nil {
			return err
		}
		return tx.Commit(ctx)
	})
}
```

`fn` może wykonać się kilka razy, więc nie wysyłaj z niej e-maili ani zdarzeń.

> **W produkcji (`Rollback` w `defer`):** po udanym `tx.Commit(ctx)` późniejszy `Rollback` nic nie robi (zwraca `pgx.ErrTxClosed`), a przy błędzie lub `panic` kończy transakcję i oddaje połączenie do puli. Dostaje osobny kontekst, bo `ctx` żądania mógł już wygasnąć. Limit 5 sekund chroni przed zawieszeniem przy zerwanej sieci.

## Ćwiczenia

1. **Wyciek połączeń przy `pool.Query`:** co się stanie z pulą `pgxpool` (mającą `MaxConns = 10`), jeśli kod wykona `rows, err := pool.Query(ctx, "SELECT ...")`, przeczyta tylko pierwszy wiersz `rows.Next()` i wyjdzie z funkcji bez **`defer rows.Close()`** (oraz bez sprawdzenia **`rows.Err()`**)?
2. **`pgx.ErrNoRows` a błąd `500`:** handler `GET /api/przystanki/{kod}` wywołuje repozytorium, które dostaje `pgx.ErrNoRows` i przekazuje go bez mapowania w górę, a middleware HTTP zwraca `500 Internal Server Error`. Jak podzielisz obsługę między repozytorium a handler?

<details><summary>Rozwiązania referencyjne</summary>

1. Dopóki `rows.Close()` nie zostanie wywołane, połączenie jest **wypożyczone z puli**. Po 10 takich żądaniach pula `MaxConns = 10` jest pusta i kolejne żądania czekają do limitu czasu w kontekście. Po sprawdzeniu `err != nil` pisz `defer rows.Close()`, a po pętli `for rows.Next()` sprawdzaj `if err := rows.Err(); err != nil` (bo błąd sieci lub rzutowania mógł przerwać strumień w połowie).
2. W repozytorium sprawdź `if errors.Is(err, pgx.ErrNoRows) { return Przystanek{}, domain.ErrNotFound }`, a w warstwie HTTP zmapuj `domain.ErrNotFound` na `404 Not Found`, dzięki czemu brak przystanku nie podnosi alarmu o błędach `500`.

</details>

## Ściągawka

| Element integracji Go + PostgreSQL | Wzorzec |
|---|---|
| Sterownik + pula + typowanie SQL | `jackc/pgx/v5/pgxpool` + `sqlc` (lub czysty SQL z `pgx.CollectRows`) |
| Parametry zapytań | `$1, $2` (dla list: `= ANY($1::bigint[])`) |
| Wstawianie tysięcy wierszy | `pool.CopyFrom(...)` (protokół `COPY`) |
| Sprzątanie transakcji i kursorów | `defer tx.Rollback(...)` oraz `defer rows.Close()` + `rows.Err()` |
| Rozpoznawanie błędów więzów | Interfejs `SQLState() string` / `*pgconn.PgError` (`23505`, `23503`, `23514`, `23P01`, `40001`) |

## Podsumowanie

1. Utrzymuj rozsądny rozmiar `pgxpool` (`MaxConns` dopasowane do rdzeni serwera bazy, nie setki połączeń na instancję) i pilnuj `defer rows.Close()` oraz `defer tx.Rollback(...)`.
2. Używaj parametrów `$1, $2` oraz `CopyFrom` do wstawiania wielu wierszy, a powtarzalny kod `Scan` zostaw `sqlc` lub funkcjom generycznym `pgx.CollectRows` / `pgx.RowToStructByName`.
3. Tłumacz kody `SQLSTATE` na błędy domenowe na granicy repozytorium, żeby logika biznesowa nie zależała od sterownika.

<!-- nawigacja -->

---

**Poprzedni moduł:** [5. Testowanie schematu, zapytań i realistyczne dane](05-testowanie-generate-series.md) · **Następny moduł:** [7. Funkcje i triggery PL/pgSQL — kiedy warto](07-plpgsql-triggery.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
