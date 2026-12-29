---
id: "7"
title: "Replikacja strumieniowa, logiczna i CDC"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/06-connection-pooling-pgbouncer.md"
---

# 7. Replikacja strumieniowa, logiczna i CDC

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [6. Connection Pooling: PgBouncer i integracja z Go](06-connection-pooling-pgbouncer.md)
- **Cele nauki:**
  1. Uruchomić i zweryfikować fizyczną **replikację strumieniową (*Streaming Replication*)** w Podmanie oraz mierzyć *replication lag* (`pg_stat_replication`, `pg_wal_lsn_diff`).
  2. Rozumieć różnicę między replikacją fizyczną a **logiczną (`PUBLICATION` / `SUBSCRIPTION`)** oraz jak **CDC (*Change Data Capture*)** zasila analitykę bez ciężkich zapytań w bazie OLTP.
  3. Zabezpieczyć klaster przed zapełnieniem dysku przez porzucone **sloty replikacji** (`max_slot_wal_keep_size`) oraz obsłużyć wzorzec *read-your-writes* z tokenem LSN.

---

Jedna instancja PostgreSQL jest pojedynczym punktem awarii (SPOF), a raporty konkurują w niej z ruchem aplikacji o dysk i cache. Replikacja utrzymuje drugą kopię danych na innym serwerze. PostgreSQL ma dwa jej rodzaje: fizyczny kopiuje cały dziennik WAL, a logiczny przesyła zmiany wierszy z wybranych tabel. Replika nie zastępuje kopii zapasowej: omyłkowy `DELETE` trafi także na nią.

Bez repliki po awarii serwera pozostaje odtwarzanie z kopii, a usługa przez ten czas stoi. Replika, przy której nikt nie rozumie opóźnienia i slotów, przynosi z kolei inne kłopoty: użytkownik nie widzi własnego wpisu, a porzucony odbiorca powoli zapełnia dysk serwera głównego. W module uruchomisz dwa kontenery z replikacją strumieniową i zmierzysz jej opóźnienie, porównasz ją z replikacją logiczną, którą można zasilać analitykę, i zabezpieczysz się przed oboma kłopotami. Na tym opierają się też dwa następne moduły, o odtwarzaniu do wybranej chwili i o automatycznym przełączaniu serwerów.

## 1. Jak to działa: Streaming Replication (fizyczna) vs Logical Replication

Większość tej tabeli wynika z jednej różnicy. Kopia bajtów musi trafić na taki sam serwer i nie da się do niej nic dopisać. Zmiany wierszy może przyjąć zupełnie inna baza, ale wtedy o schemat, sekwencje i uprawnienia po drugiej stronie trzeba zadbać osobno.

| Cecha | Replikacja strumieniowa (fizyczna) | Replikacja logiczna (`wal_level = logical`) |
|---|---|---|
| Co przesyła | Kopię bajtów WAL całego klastra | Zdekodowane zdarzenia `INSERT`/`UPDATE`/`DELETE` dla wybranych tabel |
| Wymagana zgodność wersji | Identyczna wersja major i architektura CPU | Może łączyć różne wersje major (np. PG 16 → PG 17) lub zewnętrzne systemy (CDC) |
| Zapisy na replice | Tylko `read-only` (`pg_is_in_recovery() = true`) | Replika jest normalną bazą RW (może mieć własne indeksy i inne tabele) |
| Główne zastosowanie | HA, failover, odciążenie odczytów (`read replicas`) | Aktualizacja z krótkim przestojem, wybiórcza replikacja tabel, CDC (Debezium → Kafka/ClickHouse) |

```mermaid
flowchart LR
    P["Primary (wal_level = logical)"] -->|"Streaming Replication (fizyczny WAL)"| R["Read Replica (read-only)"]
    P -->|"Logical Replication (PUBLICATION)"| S["Subskrybent PG / analityka"]
    P -->|"Logical Decoding (pgoutput)"| CDC["Konsument CDC (Debezium / Go)"]
```

## 2. Uruchomienie Streaming Replication na `postgres:17` w Podmanie

Uruchom parę kontenerów `pg-primary` i `pg-replica` w jednej sieci Podmana. Serwer główny (**primary**) przyjmuje zapisy. Replikę tworzy się z kopii jego katalogu danych, którą wykonuje `pg_basebackup`. Po starcie replika łączy się z primary, na bieżąco odbiera rekordy WAL i nakłada je na swoją kopię, tak jak przy odtwarzaniu po awarii, tylko bez końca. Dwie rzeczy łatwo pominąć:
1. W `pg_hba.conf` na Primary musi istnieć osobna reguła dla specjalnej bazy **`replication`** (`host all all ...` nie wystarcza).
2. W kontenerze `pg-replica` katalog `/var/lib/postgresql/data` musi należeć do użytkownika `postgres` przed wywołaniem `pg_basebackup -R` (flaga `-R` automatycznie tworzy `standby.signal` i wpis `primary_conninfo` w `postgresql.auto.conf`).

```console
$ podman network create pg-repl-net
$ podman run -d --name pg-primary --network pg-repl-net \
    -e POSTGRES_PASSWORD=postgres \
    docker.io/library/postgres:17 \
    -c wal_level=logical -c max_wal_senders=10 \
    -c max_replication_slots=10 -c max_slot_wal_keep_size=1GB

$ podman exec pg-primary bash -c "echo 'host replication repl_user all scram-sha-256' >> /var/lib/postgresql/data/pg_hba.conf"
$ podman exec -i pg-primary psql -v ON_ERROR_STOP=1 -U postgres <<'SQL'
SELECT pg_reload_conf();
CREATE ROLE repl_user WITH REPLICATION LOGIN PASSWORD 'repl_pass';
CREATE TABLE demo_repl (id int PRIMARY KEY, komunikat text NOT NULL);
INSERT INTO demo_repl VALUES (1, 'Start replikacji strumieniowej');
SQL

$ podman run -d --name pg-replica --network pg-repl-net \
    -e PGPASSWORD=repl_pass \
    docker.io/library/postgres:17 \
    bash -c "chown postgres:postgres /var/lib/postgresql/data && chmod 700 /var/lib/postgresql/data && gosu postgres pg_basebackup -h pg-primary -U repl_user -D /var/lib/postgresql/data -Fp -Xs -R -c fast && exec gosu postgres postgres"
```

Po pierwszym `podman run` poczekaj, aż baza wystartuje (`podman logs pg-primary`), bo inaczej kolejne polecenia się nie powiodą. Flaga `-c fast` każe `pg_basebackup` wykonać checkpoint od razu. Bez niej czeka na checkpoint rozłożony w czasie i replika milczy przez kilkadziesiąt sekund, a przy większej ilości zmian nawet kilka minut. To konfiguracja do ćwiczeń i ma dwa ograniczenia. Kontener repliki uruchamia `pg_basebackup` przy każdym starcie, więc po restarcie zakończy się błędem. Replika nie używa też slotu (`-C -S nazwa`), więc po dłuższej przerwie Primary może nie mieć już potrzebnych segmentów WAL i replikę trzeba utworzyć od nowa.

Sprawdź status replikacji na Primary i potwierdź odczyt na replice:

```sql
-- Na pg-primary:
SELECT client_addr, state, sync_state, sent_lsn, replay_lsn,
       pg_wal_lsn_diff(sent_lsn, replay_lsn) AS lag_bytes
FROM pg_stat_replication;

-- Na pg-replica:
SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn();
SELECT * FROM demo_repl;
```

Wynik z `postgres:17`:

```text
 client_addr |   state   | sync_state | sent_lsn  | replay_lsn | lag_bytes
-------------+-----------+------------+-----------+------------+-----------
 10.89.0.3   | streaming | async      | 0/3000000 | 0/3000000  |         0

 pg_is_in_recovery | pg_last_wal_replay_lsn
-------------------+------------------------
 t                 | 0/3000000

 id |           komunikat
----+--------------------------------
  1 | Start replikacji strumieniowej
```

`pg_stat_replication` ma po jednym wierszu na każdą podłączoną replikę. `sent_lsn` to pozycja w WAL wysłana do repliki, a `replay_lsn` pozycja, którą replika już nałożyła. Ich różnica w bajtach to **opóźnienie replikacji** (*replication lag*): zero oznacza, że replika nadąża. Próba `INSERT` na replice kończy się błędem `cannot execute INSERT in a read-only transaction`.

**Replikacja asynchroniczna vs synchroniczna:** domyślnie `sync_state = async` (najniższe opóźnienia zapisu na Primary, ale przy nagłej awarii giną transakcje, których replika jeszcze nie odebrała). Ustawienie `synchronous_standby_names = 'FIRST 1 (pg_replica)'` chroni potwierdzone transakcje, o ile Primary zastąpi właśnie ta replika, ale każdy `COMMIT` czeka na potwierdzenie sieciowe repliki (a jeśli jedyna replika przestanie działać, zapisy na Primary staną, dlatego tryb synchroniczny stosuje się zwykle z co najmniej 2 replikami). Nazwa musi zgadzać się z `application_name` w `primary_conninfo`; `pg_basebackup -R` jej nie ustawia, a domyślną jest `walreceiver`.

**`hot_standby_feedback = on`:** gdy na replice trwa długi raport, a `VACUUM` na Primary sprząta stare wersje wierszy, replika może anulować raport błędem `canceling statement due to conflict with recovery`. Włączenie `hot_standby_feedback = on` informuje Primary o najstarszym `xmin` repliki. Takich konfliktów będzie mniej, ale długi raport na replice **wstrzyma wtedy `VACUUM` na Primary** (ryzyko bloatu z modułu 2).

## 3. Sloty replikacji i największa pułapka dyskowa

Bez slotu Primary usuwa stare segmenty WAL według własnych potrzeb. Replika wyłączona na dłużej nie ma wtedy skąd dociągnąć brakującego fragmentu i trzeba ją budować od nowa, chyba że może go pobrać z archiwum WAL (moduł 8). Slot temu zapobiega, ale przenosi ryzyko na serwer główny.

**Slot replikacji** (`pg_replication_slots`) pilnuje na Primary, aby serwer nie usunął segmentów WAL, których replika lub konsument CDC jeszcze nie odebrał.

> **Pułapka (pełny dysk przez martwy slot):** Jeśli replika albo konektor Debezium przestanie działać na weekend, slot nadal istnieje (`active = false`), a Primary **w nieskończoność gromadzi segmenty w `pg_wal/`** aż do zapełnienia dysku i zatrzymania bazy. **Ustaw limit `max_slot_wal_keep_size`** (np. `20GB`; po przekroczeniu slot zostanie unieważniony, a replikę lub konektor trzeba będzie zainicjować od nowa) i monitoruj `pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)`.

## 4. Replikacja logiczna i CDC (*Change Data Capture*)

Replikacja fizyczna kopiuje wszystko i wymaga takiego samego serwera po drugiej stronie. Gdy analityka potrzebuje tylko dwóch tabel albo nowa baza ma inną wersję, lepsza jest replikacja logiczna. Przy `wal_level = logical` publikujesz wybrane tabele na Primary, a subskrybent odbiera strumień zmian wierszy:

```sql
-- Na Primary (wydawca):
CREATE PUBLICATION pub_sip_pozycje FOR TABLE sip.wykonane_kursy, sip.komunikaty;

-- Na Subskrybencie (osobny klaster PG):
CREATE SUBSCRIPTION sub_sip_pozycje
CONNECTION 'host=pg-primary port=5432 dbname=postgres user=repl_user password=repl_pass'
PUBLICATION pub_sip_pozycje;
```

Zanim utworzysz subskrypcję, przygotuj trzy rzeczy. Tabele o tych samych nazwach i kolumnach muszą już istnieć po stronie subskrybenta, bo DDL nie jest replikowany. `repl_user` potrzebuje `USAGE` na schemacie `sip` i prawa `SELECT` do publikowanych tabel. Bez nich `CREATE SUBSCRIPTION` się powiedzie, ale początkowe kopiowanie będzie raz po raz kończyć się błędem `permission denied for schema sip` widocznym tylko w logu subskrybenta. Tabela bez klucza głównego musi mieć ustawione `REPLICA IDENTITY`, inaczej jej `UPDATE` i `DELETE` na Primary zaczną zwracać błąd.

Ten sam mechanizm (*Logical Decoding* z wtyczką `pgoutput`) wykorzystują systemy **CDC** (np. **Debezium** lub własny konsument Go oparty na `pglogrepl`), strumieniując zmiany z tabeli OLTP (albo z tabeli `sip.outbox`) do Kafki lub ClickHouse bez zapytań analitycznych w bazie OLTP. Samo dekodowanie WAL też zużywa procesor, a konsument musi być przygotowany na powtórzone zdarzenia.

## 5. Wzorzec *read-your-writes* z tokenem LSN

Przy odciążaniu odczytów na replikę asynchroniczną użytkownik może nie zobaczyć własnej zmiany: dodaje komunikat w SIP (`INSERT` na Primary), a zaraz potem strona czyta z repliki opóźnionej o 40 ms, na której wpisu jeszcze nie ma.

Rozwiązanie bez rezygnacji z replik:
1. **Po `COMMIT`** na Primary odczytaj `SELECT pg_current_wal_lsn();` (wartość odczytana jeszcze w transakcji jest wcześniejsza niż jej zatwierdzenie, więc nie chroni przed starym odczytem) i zwróć ją (np. `0/3004A10`) w nagłówku/ciasteczku sesji klienta.
2. Gdy klient wysyła kolejne żądanie `GET`, aplikacja sprawdza na tej replice, z której będzie czytać, `SELECT pg_last_wal_replay_lsn() >= $1::pg_lsn;` (albo przez 1–2 sekundy po zapisie kieruje sesję na Primary). Od PostgreSQL 19 replika może sama poczekać, aż nałoży wskazaną pozycję, służy do tego polecenie `WAIT FOR LSN`.

## Ćwiczenia

1. Dlaczego w klastrze z jedną repliką ustawienie `synchronous_standby_names = '*'` zagraża dostępności zapisów?
2. Jakim zapytaniem na Primary sprawdzisz, ile bajtów WAL zatrzymuje aktualnie każdy slot replikacji i które sloty są nieaktywne?

<details><summary>Rozwiązania referencyjne</summary>

1. Jeśli masz tylko jedną replikę i włączysz replikację synchroniczną, to awaria lub restart tej jednej repliki sprawi, że **każdy `COMMIT` na Primary będzie bez limitu czasu czekał na jej potwierdzenie**. Tryb synchroniczny wymaga co najmniej dwóch replik (np. `ANY 1 (r1, r2)`), aby awaria jednej nie zatrzymała zapisów.
2. Zapytanie diagnostyczne na Primary:
   ```sql
   SELECT
       slot_name,
       slot_type,
       active,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
   FROM pg_replication_slots
   ORDER BY pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) DESC;
   ```

</details>

## Ściągawka

| Pojęcie / parametr | Zastosowanie |
|---|---|
| `pg_basebackup -Fp -Xs -R` | Inicjalizacja fizycznej repliki strumieniowej z gotowym `standby.signal` |
| `pg_stat_replication` + `pg_wal_lsn_diff` | Pomiar opóźnienia replikacji w bajtach na Primary |
| `max_slot_wal_keep_size` | Ochrona przed zapełnieniem dysku przez martwy slot |
| `hot_standby_feedback = on` | Chroni długie raporty na replice przed anulowaniem (kosztem wstrzymania `VACUUM` na Primary) |
| `CREATE PUBLICATION` / `SUBSCRIPTION` | Replikacja logiczna wybranych tabel (upgrade, analityka, CDC) |
| `pg_current_wal_lsn()` vs `pg_last_wal_replay_lsn()` | Implementacja spójności *read-your-writes* po stronie aplikacji Go |

## Podsumowanie

1. Replikacja strumieniowa kopiuje fizyczny WAL całego klastra (pod HA i repliki odczytowe), podczas gdy replikacja logiczna dekoduje zmiany na poziomie tabel (pod CDC i aktualizacje między wersjami major).
2. Chroń Primary parametrem `max_slot_wal_keep_size`, aby pojedyncza martwa replika lub konsument CDC nie zapełnił dysku `pg_wal/`.
3. Tam, gdzie użytkownik musi od razu zobaczyć własny zapis (*read-your-writes*), użyj tokenu LSN pobranego po `COMMIT` albo czytaj z Primary.

<!-- nawigacja -->

---

**Poprzedni moduł:** [6. Connection Pooling: PgBouncer i integracja z Go](06-connection-pooling-pgbouncer.md) · **Następny moduł:** [8. Fizyczny backup i PITR (*Point-in-Time Recovery*)](08-backup-pitr-pgbackrest.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
