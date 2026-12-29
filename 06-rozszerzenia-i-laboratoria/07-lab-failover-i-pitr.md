---
id: "7"
title: "Lab 3: Awaria lidera, replication lag i odtworzenie PITR"
difficulty: "advanced"
section: "06-rozszerzenia-i-laboratoria"
prerequisites:
  - "05-internals-i-ha/07-replikacja-streaming-logical.md"
  - "05-internals-i-ha/08-backup-pitr-pgbackrest.md"
  - "05-internals-i-ha/09-ha-failover-patroni.md"
---

# 7. Lab 3: Awaria lidera, *replication lag* i odtworzenie PITR

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** moduły [7](../05-internals-i-ha/07-replikacja-streaming-logical.md), [8](../05-internals-i-ha/08-backup-pitr-pgbackrest.md) i [9](../05-internals-i-ha/09-ha-failover-patroni.md) z części 5
- **Cele nauki:**
  1. Zasymulować nagłą awarię lidera (`podman kill`) na parze Primary + Replica i wypromować replikę.
  2. Zaimplementować w Go wzorzec ***read-your-writes*** z tokenem LSN przy sztucznym opóźnieniu repliki (`recovery_min_apply_delay`).
  3. Celowo wykonać `DELETE` bez `WHERE`, a następnie odzyskać dane za pomocą **PITR (*Point-in-Time Recovery*)**.

---

To laboratorium łączy replikację, przełączenie po awarii i odtwarzanie z backupu. Obie procedury mają kilka kroków, w których łatwo się pomylić.

Procedura, której nikt wcześniej nie wykonał, potyka się o drobiazgi: uprawnienia katalogu, brakujący segment dziennika, stary adres w konfiguracji aplikacji. Każdy z nich to minuty szukania w czasie, gdy usługa nie działa. W części A stracisz serwer główny i wypromujesz replikę, a po drodze zobaczysz w Go, jak przy spóźnionej replice nie pokazać użytkownikowi stanu sprzed jego własnego zapisu. W części B skasujesz dane poleceniem bez `WHERE` i odtworzysz je z kopii bazowej i dziennika do chwili tuż przed pomyłką. Obie części działają w kontenerach i są od siebie niezależne, więc można je powtarzać, aż kolejne kroki przestaną zaskakiwać.

## 1. Część A — Awaria lidera i *read-your-writes* przy *replication lag*

Wykorzystaj parę kontenerów `pg-primary` i `pg-replica` z [modułu 7 części 5](../05-internals-i-ha/07-replikacja-streaming-logical.md), dodając na replice opóźnienie odtwarzania WAL (`-c recovery_min_apply_delay=3s`), które udaje *replication lag*. Parametr dopisz na końcu polecenia repliki, po `exec gosu postgres postgres`. Żeby wywołać poniższe funkcje z hosta, opublikuj też porty obu kontenerów (np. `-p 127.0.0.1:55441:5432` i `-p 127.0.0.1:55442:5432`) i załaduj na Primary schemat SIP. Replika może wstawać nawet kilkadziesiąt sekund.

Po **zatwierdzonym** zapisie na Primary aplikacja Go odczytuje bieżący LSN i przekazuje go do warstwy odczytów. Ta czyta z repliki tylko wtedy, gdy jej `pg_last_wal_replay_lsn()` dogonił już token LSN, a w przeciwnym razie z Primary:

```go
package main

import (
	"context"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

func zapiszIZwrocLSN(ctx context.Context, primary *pgxpool.Pool, tresc string) (string, error) {
	tx, err := primary.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer func() {
		rCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_ = tx.Rollback(rCtx) // po udanym Commit nic nie robi
	}()

	if _, err := tx.Exec(ctx,
		`INSERT INTO sip.komunikaty (tresc, linia_id) VALUES ($1, 1)`, tresc,
	); err != nil {
		return "", err
	}

	if err := tx.Commit(ctx); err != nil {
		return "", err
	}

	// Dopiero po COMMIT: wcześniejsza pozycja nie obejmuje zatwierdzenia transakcji.
	var lsn string
	err = primary.QueryRow(ctx, `SELECT pg_current_wal_lsn()::text`).Scan(&lsn)
	return lsn, err
}

// czytaj wykonuje fn na replice, która widzi już zapis minLSN, a gdy takiej nie ma, na Primary.
func czytaj(ctx context.Context, primary, replica *pgxpool.Pool, minLSN string, fn func(*pgxpool.Conn) error) error {
	if conn, err := replica.Acquire(ctx); err == nil {
		defer conn.Release()
		dogonila := minLSN == ""
		if !dogonila {
			err = conn.QueryRow(ctx,
				`SELECT coalesce(pg_last_wal_replay_lsn() >= $1::pg_lsn, false)`, minLSN,
			).Scan(&dogonila)
		}
		if err == nil && dogonila {
			return fn(conn) // to samo połączenie, więc na pewno ten sam serwer
		}
	}
	conn, err := primary.Acquire(ctx)
	if err != nil {
		return err
	}
	defer conn.Release()
	return fn(conn)
}

func main() {
	fmt.Println("Wzorzec read-your-writes (LSN) gotowy do podpięcia do pgxpool.")
}
```

Przy opóźnieniu 3 sekund test z tymi funkcjami pokazuje trzy sytuacje. Odczyt z tokenem zaraz po zapisie trafia na Primary. Odczyt bez tokenu trafia na replikę, która nowego wiersza jeszcze nie ma. Po kilku sekundach odczyt z tym samym tokenem idzie już na replikę i widzi wiersz.

Dwa miejsca decydują o poprawności tego wzorca. LSN pobrany przed `Commit` wskazywałby pozycję sprzed zatwierdzenia transakcji, więc replika „dogoniłaby” go, zanim zobaczy nowy wiersz. Z kolei sprawdzenie i odczyt korzystają z jednego połączenia, bo przy kilku replikach za wspólnym adresem mogłyby trafić na różne serwery. Jeśli po `Commit` nie uda się odczytać LSN, zapis i tak jest zatwierdzony: nie ponawiaj go, tylko czytaj z Primary.

Teraz zasymuluj nagłą awarię lidera i promocję repliki (na produkcji robi to Patroni z [modułu 9 części 5](../05-internals-i-ha/09-ha-failover-patroni.md)):

```console
# 1. Twarde zabicie lidera (symulacja zaniku zasilania):
$ podman kill pg-primary

# 2. Promocja repliki do roli nowego Primary:
$ podman exec pg-replica gosu postgres pg_ctl promote -D /var/lib/postgresql/data

# 3. Weryfikacja, że replika przestała być w trybie recovery i przyjmuje zapisy:
$ podman exec pg-replica psql -U postgres -c "SELECT pg_is_in_recovery();"
#  pg_is_in_recovery
# -------------------
#  f
```

Zapisy, których replika nie zdążyła odebrać, przepadły. Nie uruchamiaj ponownie `pg-primary` jako serwera zapisu: powstałyby dwa Primary z różnymi danymi. Musi wrócić jako replika, po `pg_rewind` albo nowym `pg_basebackup`. Aplikacja też musi dostać nowy adres, bo `pgxpool` nadal łączy się ze starym.

## 2. Część B — Celowy `DELETE` bez `WHERE` i odzyskanie bazy przez PITR

```mermaid
flowchart LR
    T1["10:00:00 — pg_basebackup (backup bazowy)"] --> T2["10:01:00 — INSERT ważnych kursów"]
    T2 --> T3["10:01:30 — zapisany znacznik czasu (cel PITR!)"]
    T3 --> T4["10:02:00 — KATASTROFA: DELETE FROM sip.linie;"]
    T4 --> T5["Odtworzenie backupu + WAL do 10:01:30 -> dane uratowane!"]
```

Cały cykl PITR na `postgres:17` z katalogiem współdzielonym z hostem (na diagramie wyżej tabelą jest `sip.linie`, w ćwiczeniu mniejsza `demo_pitr`):

1. **Uruchom serwer z włączonym archiwizowaniem WAL** do współdzielonego katalogu `/pitr/archive`. Katalog leży w katalogu domowym, bo na macOS kontener nie widzi `/tmp` hosta:
   ```console
   $ mkdir -p ~/pg_pitr_lab/{archive,base,restore}
   $ podman run -d --name pg-pitr-src \
       -e POSTGRES_PASSWORD=postgres \
       -v ~/pg_pitr_lab:/pitr:Z \
       docker.io/library/postgres:17 \
       -c wal_level=replica \
       -c archive_mode=on \
       -c "archive_command=cp %p /pitr/archive/%f"
   ```

   Na produkcji użyj polecenia, które nie nadpisuje istniejących plików i zwraca błąd przy niepełnym zapisie; zwykłe `cp` tego nie zapewnia.
2. **Wykonaj fizyczny backup bazowy** (`pg_basebackup`):
   ```console
   $ podman exec pg-pitr-src bash -c \
       "chown postgres:postgres /pitr/archive /pitr/base && \
        gosu postgres pg_basebackup -U postgres -D /pitr/base -Fp -Xs"
   ```
3. **Zapisz dane, zanotuj czas `now()`, wykonaj `DELETE` i wymuś archiwizację bieżącego segmentu WAL (`pg_switch_wal()`):**
   ```sql
   CREATE TABLE demo_pitr (id int PRIMARY KEY, nazwa text NOT NULL);
   INSERT INTO demo_pitr VALUES (1, 'Linia 175'), (2, 'Linia 504');
   -- ZANOTUJ ten dokładny znacznik czasu (cel PITR!):
   SELECT now() AS cel_pitr;
   SELECT pg_sleep(2);

   -- KATASTROFA: przypadkowy DELETE bez WHERE!
   DELETE FROM demo_pitr;
   SELECT count(*) FROM demo_pitr; -- 0 wierszy!
   SELECT pg_switch_wal();         -- zamyka i archiwizuje bieżący segment WAL
   ```
4. **Odtwórz bazę w osobnym katalogu `/pitr/restore` do zapisanego czasu `cel_pitr`:**
   Skopiuj zawartość `/pitr/base` do `/pitr/restore` (`cp -a /pitr/base/. /pitr/restore/`), utwórz pusty plik znacznika **`recovery.signal`** i dopisz do `postgresql.auto.conf`:
   ```ini
   restore_command = 'cp /pitr/archive/%f %p'
   recovery_target_time = '<tu wklej dokładny znacznik cel_pitr>'
   recovery_target_action = 'promote'
   ```

   Katalog musi należeć do użytkownika `postgres` i mieć uprawnienia `700`, inaczej serwer nie wystartuje: `chown -R postgres:postgres /pitr/restore && chmod 700 /pitr/restore`. Polecenia wykonaj w kontenerze `pg-pitr-src` przez `podman exec`.
5. **Uruchom odtworzoną instancję** na `/pitr/restore`: nowy kontener z tym samym montowaniem i zmienną `-e PGDATA=/pitr/restore`:
   ```console
   $ podman run -d --name pg-pitr-restore -e PGDATA=/pitr/restore \
       -v ~/pg_pitr_lab:/pitr:Z docker.io/library/postgres:17
   ```

   W logu pojawi się `recovery stopping before commit of transaction …`. Potem połącz się i sprawdź zawartość `demo_pitr`:
   ```sql
   SELECT * FROM demo_pitr;
   --  id |   nazwa
   -- ----+-----------
   --   1 | Linia 175
   --   2 | Linia 504
   ```
   Oba wiersze wróciły, bo odtwarzanie zatrzymało się przed zatwierdzeniem `DELETE`. Instancja źródłowa nadal działa i zawiera wszystko, co zapisano później. Po zakończeniu laboratorium usuń kontenery i katalog `~/pg_pitr_lab`. Na Linuksie z Podmanem bez roota pliki należą do użytkownika z kontenera, więc użyj `podman unshare rm -rf ~/pg_pitr_lab`.

## Ćwiczenia

1. Dlaczego w kroku 3 przed rozpoczęciem PITR użyliśmy `SELECT pg_switch_wal();`, a co w produkcji zapewnia, że najnowsze transakcje trafiają do archiwum nawet bez ręcznego wywołania tej funkcji?
2. Co się stanie, jeśli w konfiguracji odtwarzania PITR nie utworzysz pliku `recovery.signal` w katalogu `PGDATA`?

<details><summary>Rozwiązania referencyjne</summary>

1. `pg_switch_wal()` zamyka bieżący segment WAL, dzięki czemu `archive_command` skopiuje go do `/pitr/archive`. Kopiowanie trwa chwilę, więc przed odtwarzaniem sprawdź, czy plik już tam jest. Na produkcji rolę tę pełni parametr `archive_timeout` (np. `5min`) albo strumieniowanie WAL przez `pg_receivewal`.
2. Bez pliku `recovery.signal` (w PostgreSQL 12+) serwer zignoruje parametry `restore_command` i `recovery_target_time`, uruchamiając się jako zwykła instancja ze stanu z chwili samego `pg_basebackup` (bez odtworzenia zmian z archiwum WAL).

</details>

## Ściągawka

| Narzędzie / krok | Zastosowanie |
|---|---|
| `pg_current_wal_lsn()` + `pg_last_wal_replay_lsn()` | Routing sesyjny *read-your-writes* przy replikacji asynchronicznej |
| `pg_ctl promote` (lub Patroni) | Promocja repliki do roli nowego Primary po awarii lidera |
| `recovery.signal` + `restore_command` | Uruchomienie odtwarzania PITR z archiwum WAL |
| `recovery_target_time` + `recovery_target_action = 'promote'` | Zatrzymanie odtwarzania tuż przed błędnym `DELETE`/`DROP` |
| `pg_switch_wal()` | Zamknięcie bieżącego segmentu WAL, by trafił do archiwum |

## Podsumowanie

1. Token LSN pobrany **po `COMMIT`** i odczyt z Primary, gdy replika go nie osiągnęła, pozwalają korzystać z replik mimo *replication lag*.
2. PITR (`pg_basebackup` + archiwum WAL + `recovery.signal` + `recovery_target_time`) pozwala odtworzyć bazę sprzed błędnego polecenia.
3. To ostatni moduł tutorialu. Oba ćwiczenia warto powtórzyć na kopii własnej bazy: czas odtworzenia i brakujące kroki wychodzą dopiero przy prawdziwym rozmiarze danych.

<!-- nawigacja -->

---

**Poprzedni moduł:** [6. Lab 2: Zator blokad i migracja, która zatrzymała produkcję](06-lab-deadlock-lock-queue.md) · **Koniec tutorialu!** · [Spis treści](../README.md#część-6-rozszerzenia-i-laboratoria-zepsuj-i-napraw)
