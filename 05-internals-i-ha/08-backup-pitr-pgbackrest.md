---
id: "8"
title: "Fizyczny backup i PITR (Point-in-Time Recovery)"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/07-replikacja-streaming-logical.md"
---

# 8. Fizyczny backup i PITR (*Point-in-Time Recovery*)

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [7. Replikacja strumieniowa, logiczna i CDC](07-replikacja-streaming-logical.md)
- **Cele nauki:**
  1. Rozumieć, dlaczego logiczny `pg_dump` nie wystarcza dla dużej bazy i kiedy potrzebujesz **fizycznego backupu z ciągłą archiwizacją WAL**.
  2. Wykonać fizyczny backup bazowy za pomocą **`pg_basebackup`** i zrozumieć mechanizm **PITR (*Point-in-Time Recovery*)**.
  3. Zaprojektować strategię backupów pełnych, różnicowych i przyrostowych z **`pgBackRest`** oraz zautomatyzować regularne testy odtwarzania pod założone **RPO i RTO**.

---

`pg_dump -Fc` z części 4 nadaje się do małych baz, migracji logicznych i zrzutów przed wdrożeniem. Przy bazie o rozmiarze 300 GB ma dwie wady:
1. **RPO (ile danych stracisz):** jeśli robisz dump raz dziennie o 03:00, a o 14:32 ktoś wykona `DELETE FROM sip.kursy;` bez `WHERE`, tracisz **11,5 godziny danych**.
2. **RTO (ile trwa odtworzenie):** `pg_restore` musi ponownie wczytać wszystkie wiersze (`COPY`) i zbudować indeksy od zera, co może trwać godzinami.

Rozwiązaniem jest **fizyczny backup + ciągła archiwizacja WAL**, dające **PITR (*Point-in-Time Recovery*)**: możliwość odtworzenia całej bazy z **wybranej chwili** (np. `2026-12-27 14:31:58+01`) tuż przed błędnym zapytaniem.

Bywa też, że kopie powstają co noc, ale nikt nigdy żadnej nie odtworzył, i o brakującym segmencie dziennika albo zgubionym kluczu do szyfrowania zespół dowiaduje się w dniu awarii. W module zobaczysz, z czego składa się odtwarzanie do wybranej chwili, wykonasz kopię bazową, ułożysz harmonogram w `pgBackRest` i zaplanujesz regularny test, który sprawdza, że z kopii naprawdę da się uruchomić bazę.

## 1. Jak to działa: fizyczny backup + archiwum WAL = PITR

Mechanizm PITR składa się z dwóch współpracujących elementów:
1. **Fizyczny backup bazowy (*base backup*):** spójna kopia plików katalogu `PGDATA` (tabel, indeksów, katalogów systemowych) z określonego punktu w czasie.
2. **Ciągła archiwizacja WAL (`archive_mode = on`, `archive_command`):** każdy zamknięty 16 MB segment WAL jest kopiowany do zewnętrznego repozytorium (np. S3 / MinIO / osobny serwer backupowy).

```mermaid
flowchart LR
    PG["PostgreSQL Primary"] -->|"raz w tyg.: backup pełny (base)"| REPO["Repozytorium pgBackRest (S3 / dysk)"]
    PG -->|"codziennie: diff / incr"| REPO
    PG -->|"na bieżąco: archive_command (WAL)"| REPO
    REPO -->|"odtworzenie bazy + odtworzenie WAL do 14:31:58"| RESTORE["Nowa instancja PG (PITR)"]
```

Kopia bazowa powstaje, gdy baza działa i zapisuje, więc pliki skopiowane na początku i na końcu pochodzą z różnych chwil i same nie tworzą spójnej bazy. Naprawia to WAL: odtworzenie zmian zapisanych w trakcie kopiowania i później doprowadza wszystkie pliki do jednego, spójnego stanu. Dlatego kopia bez odpowiadających jej segmentów WAL jest bezużyteczna.

Podczas odtwarzania PITR PostgreSQL:
1. Rozpakowuje fizyczny backup bazowy sprzed incydentu.
2. Wczytuje kolejne zarchiwizowane segmenty WAL (`restore_command`) i odtwarza wszystkie transakcje po kolei.
3. Zatrzymuje się w punkcie wskazanym przez `recovery_target_time` (lub `recovery_target_lsn` / `recovery_target_name`), i otwiera bazę do odczytu i zapisu (`recovery_target_action = 'promote'`).

## 2. Fizyczny backup z `pg_basebackup` (weryfikacja w Podmanie)

Fizyczny backup zrobisz wbudowanym narzędziem `pg_basebackup` (tym samym, którym w module 7 powstała replika):

```console
$ podman exec pg-primary gosu postgres pg_basebackup \
    -h localhost -U repl_user \
    -D /tmp/base_backup -Ft -z -Xs -P
```

Znaczenie flag:
- `-Ft -z` — format tar z kompresją gzip (`base.tar.gz` + `pg_wal.tar.gz`),
- `-Xs` — równoległe strumieniowanie WAL wygenerowanego *w trakcie* trwania backupu (bez niego kopia nie da się uruchomić),
- `-P` — pasek postępu.

Polecenie kopiuje cały klaster, ze wszystkimi bazami, z działającego serwera przez protokół replikacji, dlatego używa roli `repl_user` z modułu 7, która ma atrybut `REPLICATION`. Zapis do katalogu wewnątrz tego samego kontenera nadaje się tylko do prób: prawdziwa kopia musi trafić na inną maszynę, inaczej przepadnie razem z serwerem.

## 3. Produkcyjny standard: `pgBackRest`

Ręczne skrypty z `cp` w `archive_command` i `pg_basebackup` wymagają samodzielnego dopisania retencji, weryfikacji i kopiowania równoległego. (Backup przyrostowy `pg_basebackup` ma od PostgreSQL 17, z łączeniem przez `pg_combinebackup`). Te zadania przejmuje **`pgBackRest`**. Poniższa konfiguracja powstała na podstawie jego dokumentacji; ręczny PITR z archiwum WAL na `postgres:17` w Podmanie przećwiczysz w [Lab 3 części 6](../06-rozszerzenia-i-laboratoria/07-lab-failover-i-pitr.md). Wiosną 2026 rozwój projektu był na kilka tygodni wstrzymany z braku finansowania, a potem wznowiony ze wsparciem sponsorów; alternatywami są m.in. Barman i WAL-G.

Przykładowa konfiguracja `/etc/pgbackrest/pgbackrest.conf`:

```ini
[global]
repo1-type=s3
repo1-s3-bucket=sip-pg-backups
repo1-s3-endpoint=s3.eu-central-1.amazonaws.com
repo1-s3-region=eu-central-1
repo1-retention-full=4
repo1-retention-diff=14
process-max=4
compress-type=lz4
start-fast=y

[sip-prod]
pg1-path=/var/lib/postgresql/data
```

Sekcja `[global]` opisuje repozytorium i sposób pracy: kopie trafiają do S3, zachowywane są 4 pełne i 14 różnicowych, pracują 4 procesy równolegle z kompresją `lz4`, a `start-fast` wymusza checkpoint na początku, żeby kopia nie czekała na planowy. Sekcja `[sip-prod]` to tzw. *stanza*, czyli nazwa jednego klastra razem ze ścieżką do jego `PGDATA`.

Brakuje tu poświadczeń do S3 (`repo1-s3-key`, `repo1-s3-key-secret` lub rola maszyny) i szyfrowania repozytorium (`repo1-cipher-type`). Przed pierwszym backupem wykonaj `stanza-create`, a potem `check`, które sprawdza, czy WAL dociera do repozytorium. Konto używane na serwerze bazy nie powinno móc usuwać starych kopii, bo po włamaniu przepadną razem z bazą.

W `postgresql.conf` ustaw `pgBackRest` jako `archive_command`:

```ini
archive_mode = on
archive_command = 'pgbackrest --stanza=sip-prod archive-push %p'
max_wal_senders = 10
wal_level = replica
```

Gdy `archive_command` zwraca błąd, PostgreSQL zatrzymuje segmenty w `pg_wal` i ponawia próby, aż skończy się miejsce na dysku. Ustaw alert na `failed_count` w `pg_stat_archiver` i na rozmiar `pg_wal`.

Przykładowy harmonogram:
- **Niedziela 02:00:** backup pełny (`pgbackrest --stanza=sip-prod --type=full backup`).
- **Pon–Sob 02:00:** backup różnicowy (`--type=diff`) — zapisuje tylko pliki zmienione od ostatniego pełnego backupu. Do odtworzenia potrzebne są dwie kopie: pełna i ostatnia różnicowa.
- **Co godzinę (opcjonalnie):** backup przyrostowy (`--type=incr`) — zapisuje zmiany od ostatniej kopii dowolnego typu. Jest mały, a skraca RTO, bo zostaje mniej segmentów WAL do odtworzenia.

Po przypadkowym `DELETE` o `14:32:05` odtwórz bazę na osobnym hoście lub w kontenerze do stanu z `14:31:58`:

```console
$ pgbackrest --stanza=sip-prod \
    --type=time \
    --target="2026-12-27 14:31:58+01" \
    --target-action=promote \
    restore
```

> **Pułapka (`archive_timeout` a RPO):** WAL trafia do archiwum dopiero, gdy segment 16 MB się zapełni. Na bazie o małym ruchu zapisu (np. w nocy) zapełnienie 16 MB może potrwać godziny. Ustaw **`archive_timeout = '5min'`** (lub `60s`), aby segment trafiał do archiwum najpóźniej co kilka minut. Ten czas, powiększony o opóźnienie archiwizacji, określa najgorsze **RPO**. Każdy wymuszony segment ma pełne 16 MB, więc bardzo krótki limit powiększa archiwum.

## 4. Backup bez testu odtwarzania to tylko nadzieja

Backup może być niekompletny z wielu powodów: brakujący segment WAL, zły klucz szyfrowania, pominięta przestrzeń tabel. Wykryje to dopiero odtworzenie. Zautomatyzuj cotygodniowe zadanie (np. w kontenerze Podmana na osobnej maszynie), które:
1. Pobiera najnowszy backup + WAL i wykonuje pełny `restore`.
2. Uruchamia PostgreSQL, sprawdza `SELECT count(*) FROM sip.kursy;` i integralność danych (`amcheck` na działającej bazie lub `pg_checksums --check` po jej zatrzymaniu).
3. Mierzy czas odtworzenia (**RTO**) i publikuje metrykę do monitoringu, który alarmuje, gdy od 7 dni żaden test się nie powiódł.

## Ćwiczenia

1. Jaką rolę pełni `archive_timeout` i dlaczego bez niego RPO przy małym ruchu może wynosić kilka godzin mimo włączonej ciągłej archiwizacji WAL?
2. Ktoś omyłkowo usunął dane o `10:15:00`. Bazę odtworzono przez PITR do `10:14:50` na tym samym serwerze: stare `PGDATA` zostało nadpisane, zanim ktokolwiek sprawdził, czy to właściwa sekunda. Dlaczego to błąd i jak odtworzyć bazę bezpieczniej?

<details><summary>Rozwiązania referencyjne</summary>

1. PostgreSQL wywołuje `archive_command` domyślnie dopiero po zapełnieniu całego 16-megabajtowego segmentu WAL. Jeśli baza generuje mało zapisów, jeden segment może zapełniać się godzinami — w razie utraty dysku Primary wszystkie transakcje z tego niepełnego segmentu przepadają. `archive_timeout = '5min'` wymusza rotację i archiwizację segmentu najpóźniej po 5 minutach.
2. Nadpisując produkcyjne `PGDATA`, tracisz możliwość ponownego cofnięcia się o kilka sekund lub wyciągnięcia transakcji, które zaszły *po* `10:15:00` w innych tabelach. Odtwarzaj w **osobnym katalogu lub na osobnej instancji**, sprawdź zawartość tabel (np. z `recovery_target_action = 'pause'`), a dopiero potem przenieś brakujące wiersze lub przełącz ruch na odtworzoną bazę.

</details>

## Ściągawka

| Pojęcie / narzędzie | Rola w strategii backupu |
|---|---|
| `pg_basebackup -Ft -z -Xs` | Wbudowany fizyczny backup bazowy ze strumieniowaniem WAL |
| `archive_mode = on` + `archive_command` | Ciągła archiwizacja zamkniętych segmentów WAL do zewnętrznego repozytorium |
| `archive_timeout` | Górna granica utraty danych (RPO) przy niskim ruchu zapisu |
| `pgBackRest` | Backup (full/diff/incr, równoległa kompresja `lz4`, S3, PITR) |
| `recovery_target_time` + `recovery_target_action` | Zatrzymanie odtwarzania WAL w wybranej chwili |

## Podsumowanie

1. Dla dużych i ważnych baz użyj fizycznego backupu z ciągłą archiwizacją WAL (np. `pgBackRest`): RPO spada do minut, a odtworzenie jest szybsze niż z `pg_dump`.
2. Ustaw `archive_timeout`, żeby RPO nie rosło poza godzinami szczytu.
3. Testuj odtwarzanie automatycznie i ustaw alert na nieudany test. PITR wykonuj na osobnej instancji.

<!-- nawigacja -->

---

**Poprzedni moduł:** [7. Replikacja strumieniowa, logiczna i CDC](07-replikacja-streaming-logical.md) · **Następny moduł:** [9. Wysoka dostępność (HA) i failover z Patroni](09-ha-failover-patroni.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
