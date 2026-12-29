---
id: "3"
title: "WAL, checkpointy i architektura pamięci"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/02-autovacuum-bloat-wraparound.md"
---

# 3. WAL, checkpointy i architektura pamięci

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [2. `autovacuum`, *bloat* i Transaction ID Wraparound](02-autovacuum-bloat-wraparound.md)
- **Cele nauki:**
  1. Zrozumieć współpracę między **`shared_buffers`** a **OS page cache** oraz rolę procesów `bgwriter` i `checkpointer`.
  2. Zrozumieć mechanizm **WAL (*Write-Ahead Log*)**, `full_page_writes` oraz zjawisko *checkpoint spikes* i *write amplification*.
  3. Dobierać `checkpoint_timeout`, `max_wal_size` oraz `synchronous_commit` (`on` / `local` / `off`) pod kątem trwałości i opóźnień.

---

`COMMIT` musi zostawić dane na dysku, a mimo to nie zapisuje zmienionych stron tabel, bo leżą w wielu miejscach i trwałoby to długo. Zapisuje tylko dziennik WAL. Zmienione strony trafiają na dysk później, podczas checkpointu, i wtedy mogą pojawić się regularne skoki opóźnień (*latency spikes*). Ten moduł pokazuje, jak te mechanizmy działają i jak je ustawić.

Bez tej wiedzy dwa zdarzenia wyglądają na zagadkę. Opóźnienia zapisów rosną co kilka minut, choć ruch jest równy, a po zmianie ustawień na „szybsze” po awarii zasilania brakuje ostatnich transakcji. Oba wynikają z tego, kiedy dane trafiają na dysk i na co czeka `COMMIT`. Prześledzisz więc drogę zmiany od pamięci do pliku, zobaczysz, co robi checkpoint i dlaczego tuż po nim dziennik rośnie szybciej, a na końcu dobierzesz do rodzaju danych kompromis między szybkością a możliwą stratą. To nie tylko sprawa administratora: jednym ustawieniem w transakcji decydujesz, ile ryzykujesz przy zapisie telemetrii, a ile przy sprzedaży biletu.

## 1. Jak to działa: podwójne buforowanie (`shared_buffers` + OS page cache)

PostgreSQL używa buforowanego I/O systemu operacyjnego, więc dane przechodzą przez dwie warstwy pamięci RAM:
1. **`shared_buffers`** — własna pula 8-kilobajtowych buforów PostgreSQL współdzielona między wszystkimi procesami (zalecany punkt startowy: ok. **25% RAM** serwera dedykowanego pod bazę).
2. **OS page cache** — bufor jądra systemu operacyjnego (pozostała wolna pamięć RAM).

```mermaid
flowchart LR
    APP["Backend (zapytanie)"] --> SB["shared_buffers (RAM PG)"]
    SB -->|"dirty buffers (bgwriter / checkpointer)"| OS["OS Page Cache"]
    APP -->|"COMMIT (sekwencyjny zapis)"| WAL["WAL (pg_wal) + fsync"]
    OS -->|"flush na dysk"| DATA["Pliki danych (base/)"]
```

Gdy zmieniasz wiersz (`UPDATE`), backend modyfikuje stronę w `shared_buffers` (oznaczając ją jako *dirty* — brudną), dopisuje niewielki rekord zmiany do **WAL** i przy `COMMIT` wymusza zapis na dysk (`fsync`) **tylko pliku WAL**, który rośnie sekwencyjnie. Czas `COMMIT` zależy więc głównie od szybkości `fsync` na dysku z `pg_wal`. `fsync` to polecenie dla systemu operacyjnego: zapisz te dane trwale i odpowiedz dopiero wtedy. Zwykły zapis trafia tylko do pamięci podręcznej systemu i przy zaniku zasilania by przepadł.

Brudne strony zapisują w tle dwa procesy. **`checkpointer`** co pewien czas zapisuje je wszystkie, a **`bgwriter`** na bieżąco oczyszcza te, które za chwilę będą potrzebne na inne dane, żeby zapytanie nie musiało robić tego samo.

Zawartość `shared_buffers` pokazuje rozszerzenie `pg_buffercache`. Każdy jego wiersz to jeden bufor; warunek `relfilenode IS NOT NULL` odrzuca puste, a `isdirty` oznacza stronę zmienioną i jeszcze niezapisaną:

```sql
CREATE EXTENSION IF NOT EXISTS pg_buffercache;

SELECT
    count(*) AS cached_buffers,
    count(*) FILTER (WHERE isdirty) AS dirty_buffers,
    pg_size_pretty(count(*) * 8192) AS cached_size
FROM pg_buffercache
WHERE relfilenode IS NOT NULL;
```

Przykładowy wynik z `postgres:17`:

```text
 cached_buffers | dirty_buffers | cached_size
----------------+---------------+-------------
            683 |           433 | 5464 kB
```

W tym przykładzie PostgreSQL trzyma w pamięci 683 strony, czyli ok. 5 MB, a 433 z nich są zmienione i jeszcze niezapisane do plików danych. Nie trzeba się z tym spieszyć, bo zatwierdzone zmiany można w razie awarii odtworzyć z WAL.

## 2. Jak to działa: WAL, `full_page_writes` i checkpointy

Dziennik **WAL** (*Write-Ahead Log*, w katalogu `pg_wal/`, segmenty po 16 MB) gwarantuje trwałość (*Durability* z ACID): po nagłym zaniku zasilania PostgreSQL odtwarza wszystkie zatwierdzone zmiany od ostatniego punktu kontrolnego (**checkpoint**). Działa to dzięki jednej regule, od której pochodzi nazwa *write-ahead*: opis zmiany musi znaleźć się na dysku, zanim trafi tam zmieniona strona.

Pozycję w strumieniu WAL określa 64-bitowy adres **LSN (*Log Sequence Number*)**:

```sql
SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());
```

Wynik z `postgres:17`:

```text
 pg_current_wal_lsn |     pg_walfile_name
--------------------+--------------------------
 0/1775338          | 000000010000000000000001
```

`0/1775338` to pozycja w dzienniku, a druga kolumna to nazwa pliku w `pg_wal/`, w którym ta pozycja leży. Różnica dwóch LSN to liczba bajtów WAL zapisanych między nimi, dlatego w ten sposób mierzy się też opóźnienie repliki.

Co robi **checkpoint**?
1. Zapisuje wszystkie brudne strony z `shared_buffers` na dysk i wywołuje `fsync` plików danych.
2. Zapisuje w WAL rekord checkpointu — od tego momentu starsze segmenty WAL nie są już potrzebne do odtworzenia po awarii i mogą zostać usunięte lub użyte ponownie, o ile nie czeka na nie archiwizacja albo slot replikacji.

Skąd biorą się **checkpoint spikes** i **write amplification**?
- System operacyjny zapisuje dysk w blokach po 4 KB, a strona PostgreSQL ma **8 KB**. Jeśli zasilanie zniknie w połowie zapisu, na dysku zostanie strona złożona z nowej i starej połowy (*torn page*).
- Aby się przed tym chronić, PostgreSQL ma domyślnie włączone **`full_page_writes = on`**: przy **pierwszej modyfikacji każdej strony po checkpoincie** do WAL trafia cały 8-kilobajtowy obraz strony (*Full Page Image, FPI*) zamiast samej zmiany, zwykle znacznie mniejszej.
- Jeśli checkpointy występują zbyt często (np. co 30 sekund, bo `max_wal_size = 1GB` jest za mały), duża część `UPDATE` zapisuje do WAL całą stronę. Rośnie obciążenie dysku i sieci replikacji.

W **PostgreSQL 17** statystyki checkpointera wydzielono do osobnego widoku **`pg_stat_checkpointer`** (wcześniej były częścią `pg_stat_bgwriter`). Pokazuje on, ile checkpointów wykonano na żądanie, najczęściej z powodu rozmiaru WAL (`num_requested`), a ile planowo, po upływie czasu (`num_timed`):

```sql
SELECT num_timed, num_requested, buffers_written
FROM pg_stat_checkpointer;

SELECT buffers_clean, maxwritten_clean, buffers_alloc
FROM pg_stat_bgwriter;
```

Przykładowy wynik z `postgres:17`:

```text
 num_timed | num_requested | buffers_written
-----------+---------------+-----------------
         0 |             1 |               0

 buffers_clean | maxwritten_clean | buffers_alloc
---------------+------------------+---------------
             0 |                0 |           582
```

Jeśli na produkcji `num_requested` jest duże względem `num_timed`, podnieś `max_wal_size` (np. z domyślnego `1GB` do `8GB–32GB`), wydłuż `checkpoint_timeout` (np. `15min` zamiast `5min`), upewnij się, że `checkpoint_completion_target = 0.9` (rozkłada zapis na 90% interwału) oraz włącz `wal_compression = lz4` (zmniejsza rozmiar FPI w WAL). Kosztem rzadszych checkpointów jest dłuższy start po awarii, bo trzeba odtworzyć więcej WAL, i więcej miejsca na `pg_wal`.

> **Pułapka:** Nie ustawiaj `full_page_writes = off` na typowym systemie plików (ext4/XFS/APFS): zanik zasilania w trakcie zapisu strony może trwale uszkodzić tabelę. Zamiast wyłączać FPI, zmniejsz ich liczbę przez większy `max_wal_size`, dłuższy `checkpoint_timeout` i `wal_compression = lz4`.

## 3. `synchronous_commit` — świadomy handel między opóźnieniem a RPO

Czekanie na dysk, a tym bardziej na replikę, to zwykle znacząca część krótkiej transakcji, a nie każda dana jest warta tej ceny. Zgubiona sekunda pozycji GPS nic nie kosztuje, bo za chwilę przyjdzie następna próbka. Zgubiona sprzedaż biletu to reklamacja i niezgodność w księgach.

Parametr `synchronous_commit` można ustawiać także **dla pojedynczej transakcji** (`SET LOCAL synchronous_commit = ...`), więc jedna aplikacja może mieć różne gwarancje trwałości. Skrót RPO (*Recovery Point Objective*) oznacza dopuszczalną utratę danych po awarii:

| Wartość | Na co czeka `COMMIT`? | Zastosowanie w SIP |
|---|---|---|
| `on` (domyślna) | Zapis WAL na dysk Primary + potwierdzenie zapisu WAL na replice synchronicznej (jeśli skonfigurowana) | Rozkłady jazdy, bilety, płatności, `sip.outbox` |
| `local` | Tylko zapis WAL na dysk Primary (nie czeka na replikę synchroniczną) | Dane, które mogą zniknąć przy awarii całego serwera Primary |
| `off` | Bufor WAL w RAM (zapis w tle co `wal_writer_delay`, domyślnie 200 ms) — **po awarii mogą zniknąć transakcje z ostatnich ok. 0,6 s, ale baza pozostaje spójna** | Telemetria GPS (`sip.pozycje_pojazdow`), logi kliknięć |

Szybszy zapis telemetrii GPS bez zmiany gwarancji dla reszty bazy:

```sql
BEGIN;
SET LOCAL synchronous_commit = off;
INSERT INTO sip.pozycje_pojazdow (pojazd_id, linia_id, zarejestrowano_o, opoznienie_sec)
VALUES (101, 1, now(), 30);
COMMIT;
```

## Ćwiczenia

1. Na serwerze produkcyjnym widzisz w `pg_stat_checkpointer`: `num_timed = 12`, `num_requested = 480` w ciągu doby, a wykres zapisu na dysk ma regularne szpilki co 2–3 minuty. Co jest przyczyną i jakie trzy parametry zmienisz?
2. Czy `SET LOCAL synchronous_commit = off;` może spowodować uszkodzenie struktury bazy danych (*corruption*) w razie nagłego wyłączenia zasilania?

<details><summary>Rozwiązania referencyjne</summary>

1. Zbyt mały `max_wal_size` powoduje ciągłe wymuszone checkpointy (`num_requested`), co zwiększa liczbę *Full Page Writes* i obciążenie dysku. Trzy zmiany: (1) zwiększyć `max_wal_size` (np. do `16GB`), (2) zwiększyć `checkpoint_timeout` (np. do `15min`) przy `checkpoint_completion_target = 0.9`, (3) włączyć `wal_compression = lz4`.
2. **Nie.** `synchronous_commit = off` nie narusza spójności bazy ani nie zostawia częściowo zapisanych transakcji, bo strony danych nadal trafiają na dysk dopiero po swoim WAL. Kosztem jest możliwość utraty ostatnich kilkuset milisekund *już potwierdzonych* aplikacji transakcji, których rekord WAL nie zdążył trafić z bufora na dysk przed awarią.

</details>

## Ściągawka

| Element / parametr | Zasada |
|---|---|
| `shared_buffers` | Punkt startowy ~25% RAM; resztę wykorzystuje OS page cache |
| `pg_stat_checkpointer` (PG 17) | Jeśli `num_requested` dominuje nad `num_timed`, podnieś `max_wal_size` |
| `full_page_writes = on` | Ochrona przed *torn pages*; ograniczaj koszt przez rzadsze checkpointy + `wal_compression = lz4` |
| `checkpoint_completion_target = 0.9` | Rozkłada zapis brudnych stron na 90% czasu między checkpointami |
| `SET LOCAL synchronous_commit = off` | Przyspiesza zapis telemetrii bez ryzyka uszkodzenia spójności bazy |

## Podsumowanie

1. `COMMIT` czeka tylko na sekwencyjny zapis WAL; brudne strony zapisują później `bgwriter` i `checkpointer`.
2. Zbyt częste checkpointy (niski `max_wal_size`) zwiększają liczbę *Full Page Writes* i opóźnienia; w PostgreSQL 17 pokazuje je `pg_stat_checkpointer`.
3. `synchronous_commit` ustawiany per transakcja pozwala przyspieszyć zapis telemetrii bez obniżania trwałości pozostałych danych.

<!-- nawigacja -->

---

**Poprzedni moduł:** [2. `autovacuum`, *bloat* i Transaction ID Wraparound](02-autovacuum-bloat-wraparound.md) · **Następny moduł:** [4. Jak myśli Query Planner: statystyki i algorytmy złączeń](04-planner-statystyki-joiny.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
