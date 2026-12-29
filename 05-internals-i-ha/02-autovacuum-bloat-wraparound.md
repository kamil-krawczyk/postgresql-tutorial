---
id: "2"
title: "autovacuum, bloat i Transaction ID Wraparound"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/01-mvcc-strony-hot-toast.md"
---

# 2. `autovacuum`, *bloat* i Transaction ID Wraparound

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [1. Strony 8 KB, MVCC, HOT updates i TOAST](01-mvcc-strony-hot-toast.md)
- **Cele nauki:**
  1. Zrozumieć cykl pracy demona **`autovacuum`**, jego progi wyzwalania oraz budżet kosztowy I/O (`vacuum_cost_limit`).
  2. Mierzyć ***bloat*** tabel i indeksów (`pgstattuple`) i znajdować blokery czyszczenia (*long transactions*, *replication slots*, *prepared transactions*).
  3. Zrozumieć mechanizm **Transaction ID (XID) Wraparound**, monitorować `age(relfrozenxid)` oraz odzyskiwać miejsce na dysku bez przestojów (`pg_repack`).

---

`UPDATE` i `DELETE` zostawiają po sobie martwe krotki. Jeśli `autovacuum` nie nadąża z ich sprzątaniem albo coś go blokuje, tabela i jej indeksy rosną mimo stałej liczby wierszy (*bloat*), a zapytania czytają strony bez użytecznych danych. W skrajnym przypadku baza przestaje przyjmować zapisy, żeby nie utracić danych z powodu **XID Wraparound**.

Częsty przebieg: baza długo działa bez interwencji, potem zapytania zwalniają, a dysk się zapełnia, choć liczba wierszy stoi w miejscu. Ktoś uruchamia `VACUUM FULL`, tabela jest zablokowana na cały czas przepisywania, a po pewnym czasie problem wraca, bo przyczyna została. Może nią być próg sprzątania zbyt wysoki dla dużej tabeli, zapomniana transakcja albo porzucony slot replikacji. Dlatego kolejność jest tu ważna: najpierw diagnoza, potem leczenie. W module policzysz, kiedy `autovacuum` faktycznie rusza, zmierzysz *bloat*, sprawdzisz, co może wstrzymywać sprzątanie, i zobaczysz, skąd bierze się awaryjne zatrzymanie zapisów. Na końcu odzyskasz miejsce bez zamykania ruchu.

## 1. Jak to działa: kiedy i jak uruchamia się `autovacuum`

Proces `autovacuum launcher` okresowo (co `autovacuum_naptime`, domyślnie `1 min`) sprawdza statystyki tabel i uruchamia workery (`autovacuum_max_workers`, domyślnie `3`). Tabela trafia do kolejki sprzątania, gdy liczba martwych krotek przekroczy próg:

```math
\text{próg VACUUM} = \text{autovacuum\_vacuum\_threshold} + \text{autovacuum\_vacuum\_scale\_factor} \times \text{reltuples}
```

Domyślnie jest to `50 + 0.2 * reltuples`. Dla małej tabeli o 1000 wierszach próg wynosi 250 martwych krotek. Dla tabeli o **50 milionach wierszy** `autovacuum` czeka aż na **10 milionów martwych krotek**.

Dodatkowo `autovacuum` jest celowo spowalniany, żeby nie zajął całej przepustowości dysku (`autovacuum_vacuum_cost_delay = 2ms`, a limit kosztu `autovacuum_vacuum_cost_limit` domyślnie wynosi `-1`, czyli bierze `vacuum_cost_limit = 200` i dzieli go między wszystkie aktywne workery). Na dyskach NVMe domyślny limit bywa za niski dla tabel z dużą liczbą zapisów.

Dlatego dla dużych lub często zmienianych tabel (jak `sip.outbox` czy tabela statusów pojazdów) ustaw progi **osobno**:

```sql
ALTER TABLE sip.outbox SET (
    autovacuum_vacuum_scale_factor = 0.01,
    autovacuum_vacuum_threshold = 500,
    autovacuum_analyze_scale_factor = 0.01,
    autovacuum_vacuum_cost_limit = 1000
);
```

## 2. Skąd bierze się *bloat* i jak go mierzyć (`pgstattuple`)

Zwykły `VACUUM` **nie oddaje miejsca systemowi operacyjnemu** (poza przypadkiem, gdy puste strony leżą na samym końcu pliku tabeli). Zamiast tego oznacza wolne miejsce w *Free Space Map*, żeby kolejne `INSERT`/`UPDATE` mogły je ponownie wykorzystać.

*Bloat* powstaje, gdy martwe krotki narastają szybciej niż `VACUUM` zdąży je posprzątać, albo gdy coś **zablokuje przesuwanie horyzontu widoczności (`xmin` horizon)**. Ten horyzont to najstarsza transakcja, która może jeszcze potrzebować starych wersji wierszy: `VACUUM` może usunąć tylko to, co stało się martwe przed nią. Jedna zapomniana sesja wstrzymuje więc sprzątanie we wszystkich tabelach bazy. Zatrzymują go:
1. Długo otwarta transakcja (`pg_stat_activity`), także w stanie **`idle in transaction`**. Zatrzymuje horyzont, jeśli coś zapisała (ma `backend_xid`) albo trzyma snapshot (`backend_xmin`): w `REPEATABLE READ`, podczas długiego zapytania lub z otwartym kursorem. Transakcja `READ COMMITTED`, która tylko odczytała dane i czeka, zwalnia snapshot po każdym zapytaniu i `VACUUM` nie przeszkadza.
2. Nieaktywny **slot replikacji** (zakładka na serwerze, która pamięta, dokąd doszedł odbiorca replikacji, moduł 7) z ustawionym `xmin` / `catalog_xmin` (`pg_replication_slots`). Sam `catalog_xmin` wstrzymuje tylko sprzątanie katalogów systemowych.
3. Porzucona transakcja dwufazowa (**`pg_prepared_xacts`**), czyli przygotowana przez `PREPARE TRANSACTION` i nigdy niezatwierdzona ani niewycofana. Przetrwa nawet restart serwera.
4. Replika (serwer z kopią danych do odczytu) z włączonym `hot_standby_feedback = on`, na której trwa wielogodzinny raport: replika zgłasza serwerowi głównemu, których wersji jeszcze potrzebuje.

Udział martwych krotek i wolnego miejsca w tabeli zmierzysz rozszerzeniem `pgstattuple` (na dużych tabelach produkcyjnych użyj lżejszego `pgstattuple_approx`, który pomija strony `all_visible`). Przykład mierzy tabelę `sip.demo_hot` z modułu 1:

```sql
CREATE EXTENSION IF NOT EXISTS pgstattuple;

SELECT
    table_len,
    tuple_count,
    dead_tuple_count,
    dead_tuple_percent,
    free_space,
    free_percent
FROM pgstattuple('sip.demo_hot');
```

Wynik z `postgres:17` (dla świeżo odkurzonej małej tabeli):

```text
 table_len | tuple_count | dead_tuple_count | dead_tuple_percent | free_space | free_percent
-----------+-------------+------------------+--------------------+------------+--------------
      8192 |           1 |                0 |                  0 |       8104 |        98.93
```

Tabela ma jedną stronę i jeden żywy wiersz, stąd prawie 99% wolnego miejsca. To nie jest *bloat*, bo tabela z danymi nie może zająć mniej niż jednej strony. Niepokoi dopiero wysoki `free_percent` lub `dead_tuple_percent` na dużej tabeli. Czytając `free_percent`, pamiętaj też o `fillfactor`, który zostawia część miejsca celowo.

Dla indeksów B-Tree używaj `pgstatindex('nazwa_indeksu')` i obserwuj kolumnę `avg_leaf_density` — indeks B-Tree ma zazwyczaj `65–90%` wypełnienia liści; spadek poniżej `30–40%` przy dużym rozmiarze indeksu oznacza *index bloat*.

## 3. Jak to działa: Transaction ID (XID) Wraparound

Identyfikatory transakcji (`xmin`, `xmax`) w PostgreSQL są **32-bitowymi liczbami bez znaku** (~4,2 miliarda wartości) traktowanymi cyklicznie jak tarcza zegara: połowa zakresu (~2,1 mld) to przeszłość, a druga połowa to przyszłość.

```mermaid
flowchart LR
    A["Bieżący XID"] -->|"po 200 mln (freeze_max_age)"| B["Wymuszony autovacuum (anti-wraparound)"]
    B -->|"zamrażanie starych krotek (Frozen)"| C["Bezpieczny XID age"]
    A -->|"jeśli zamrażanie zablokowane do ~2.1 mld"| D["STOP zapisów! (ERROR: database is not accepting commands)"]
```

Gdyby stara krotka ze starym `xmin` została na dysku bez oznaczenia jako *zamrożona* (*frozen*) przez ponad 2 miliardy transakcji, po „przekręceniu licznika” wyglądałaby na pochodzącą z przyszłości i zniknęłaby z wyników zapytań.

Dlatego `VACUUM` okresowo **zamraża** stare krotki (ustawiając w nagłówku krotki flagę `HEAP_XMIN_FROZEN`), dzięki czemu są one widoczne dla wszystkich transakcji niezależnie od bieżącego XID. Gdy wiek najstarszego niezamrożonego XID tabeli (`age(relfrozenxid)`) przekroczy `autovacuum_freeze_max_age` (domyślnie `200 000 000`), PostgreSQL uruchamia **anti-wraparound `autovacuum`**, nawet jeśli `autovacuum` jest globalnie wyłączony. Ten wariant nie ustępuje blokadom: `ALTER TABLE` musi poczekać, aż skończy.

Wiek XID tabel pokazuje zapytanie:

```sql
SELECT
    relname,
    age(relfrozenxid) AS xid_age,
    round(100.0 * age(relfrozenxid) / 2147483647, 2) AS pct_to_wraparound,
    pg_size_pretty(pg_total_relation_size(oid)) AS total_size
FROM pg_class
WHERE relnamespace = 'sip'::regnamespace AND relkind = 'r'
ORDER BY age(relfrozenxid) DESC
LIMIT 5;
```

Wynik z `postgres:17`:

```text
      relname       | xid_age | pct_to_wraparound | total_size
--------------------+---------+-------------------+------------
 przewoznicy        |      55 |              0.00 | 48 kB
 linie              |      54 |              0.00 | 48 kB
 przystanki         |      53 |              0.00 | 64 kB
 warianty_trasy     |      51 |              0.00 | 48 kB
 wariant_przystanki |      49 |              0.00 | 40 kB
```

`xid_age` mówi, jak daleko `relfrozenxid` tabeli został za bieżącym numerem transakcji. Na świeżej bazie to kilkadziesiąt wobec 200 milionów, przy których rusza wymuszone sprzątanie, więc udział drogi do *wraparound* zaokrągla się do zera. Na działającym systemie ważny jest trend: wiek rośnie, a po zamrożeniu spada. Jeśli rośnie dalej, choć dawno przekroczył `autovacuum_freeze_max_age`, coś blokuje `VACUUM` albo `autovacuum` nie nadąża.

> **Pułapka:** W produkcji ustaw alert na `max(age(datfrozenxid))` z `pg_database` przy progu **500 mln – 1 mld** (czyli 25–50% drogi do wraparound). Blisko granicy ok. 2,1 miliarda baza przestaje nadawać nowe identyfikatory: odczyty działają, zapisy kończą się błędem. Trzeba wtedy zakończyć stare transakcje, usunąć porzucone sloty i wykonać `VACUUM` w całej bazie. Od dawna nie wymaga to trybu single-user, choć starsze poradniki tak radzą.

## 4. Odzyskiwanie miejsca bez przestoju: `REINDEX CONCURRENTLY` i `pg_repack`

Gdy tabela lub indeks zajmuje 40 GB przy 4 GB danych:
- **Dla indeksów:** wbudowane `REINDEX INDEX CONCURRENTLY nazwa_indeksu;` przebudowuje indeks bez blokowania odczytów i zapisów. Przerwane zostawia nieużywany indeks z końcówką `_ccnew`, który trzeba usunąć.
- **Dla tabel:** `VACUUM FULL` trzyma blokadę `ACCESS EXCLUSIVE` przez cały czas przepisywania tabeli, więc na produkcji wymaga przestoju. Bez niego działa rozszerzenie **`pg_repack`** (PostgreSQL 19 ma wbudowane `REPACK (CONCURRENTLY)`):
  1. Tworzy tabelę-cień z tym samym schematem oraz tabelę logu zmian (z triggerem na `INSERT`/`UPDATE`/`DELETE`).
  2. Kopiuje wszystkie aktualne wiersze i buduje indeksy (bez blokowania aplikacji).
  3. Aplikuje zmiany z logu i bierze krótką blokadę `ACCESS EXCLUSIVE`, żeby podmienić pliki i usunąć starą wersję. Na tę blokadę też trzeba poczekać, więc długie zapytanie potrafi wydłużyć ten krok.

*(Uwaga: `pg_repack` wymaga tabeli z kluczem głównym `PRIMARY KEY` lub niepustym `UNIQUE`, oraz zapasu wolnego miejsca na dysku równego co najmniej rozmiarowi odtwarzanej tabeli z indeksami. Wywołanie i usunięcie bloatu jest w [Lab 1 w części 6](../06-rozszerzenia-i-laboratoria/05-lab-bloat-i-autovacuum.md).)*

## Ćwiczenia

1. Jak sprawdzisz, czy w klastrze istnieje sesja `idle in transaction` albo porzucony slot replikacji, które blokują sprzątanie martwych krotek?
2. Tabela `sip.wykonane_kursy` ma 20 milionów wierszy i 500 tys. aktualizacji dziennie. Dlaczego domyślny `autovacuum` może nie uruchamiać się na niej przez ponad tydzień i jakie ustawienia `ALTER TABLE ... SET (...)` to zmienią?

<details><summary>Rozwiązania referencyjne</summary>

1. Sprawdź `pg_stat_activity` oraz `pg_replication_slots` (`xmin` i `catalog_xmin`). Zapytanie poniżej filtruje po `backend_xmin`, więc pominie sesję, która w `READ COMMITTED` coś zapisała i czeka: ma ona tylko `backend_xid`. W praktyce użyj warunku `backend_xmin IS NOT NULL OR backend_xid IS NOT NULL`, a dodatkowo zajrzyj do `pg_prepared_xacts`:
   ```sql
   SELECT pid, state, now() - xact_start AS czas, backend_xmin, left(query, 60)
   FROM pg_stat_activity
   WHERE backend_xmin IS NOT NULL
   ORDER BY age(backend_xmin) DESC;

   SELECT slot_name, active, xmin, catalog_xmin
   FROM pg_replication_slots;
   ```
2. Domyślny próg to `50 + 0.2 * 20_000_000 = 4 000 050` martwych krotek — przy 500 tys. `UPDATE` dziennie tabela osiągnie próg dopiero po 8 dniach. Rozwiązanie: obniżenie `autovacuum_vacuum_scale_factor` do `0.01` (albo nawet `0.0` z wysokim `autovacuum_vacuum_threshold = 50000`), dzięki czemu `autovacuum` będzie uruchamiał się regularnie co kilka godzin, zanim powstanie bloat.

</details>

## Ściągawka

| Narzędzie / parametr | Zastosowanie |
|---|---|
| `autovacuum_vacuum_scale_factor` (per tabela) | Zmniejszenie z `0.2` do `0.01–0.05` dla dużych/gorących tabel |
| `pgstattuple` / `pgstattuple_approx` | Pomiar `dead_tuple_percent` i `free_percent` w tabeli |
| `pgstatindex` | Pomiar gęstości liści (`avg_leaf_density`) indeksu B-Tree |
| `age(relfrozenxid)` / `age(datfrozenxid)` | Monitoring dystansu do Transaction ID Wraparound |
| `REINDEX INDEX CONCURRENTLY` | Odbudowa rozrośniętego indeksu bez blokowania zapisów |
| `pg_repack` | Odzyskanie miejsca z rozrośniętej tabeli bez `VACUUM FULL` |

## Podsumowanie

1. Domyślny próg `autovacuum` (20% tabeli) jest za wysoki dla dużych tabel — ustaw `scale_factor` i `cost_limit` indywidualnie dla najbardziej aktywnych tabel.
2. Zanim usuniesz *bloat*, znajdź jego przyczynę: długą transakcję, porzucony slot replikacji albo zbyt rzadki lub wolny `autovacuum`. Inaczej wróci.
3. Monitoruj `age(datfrozenxid)` pod kątem XID Wraparound, a do odzyskiwania miejsca na działającej produkcji używaj `REINDEX CONCURRENTLY` i `pg_repack` zamiast `VACUUM FULL`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [1. Strony 8 KB, MVCC, HOT updates i TOAST](01-mvcc-strony-hot-toast.md) · **Następny moduł:** [3. WAL, checkpointy i architektura pamięci](03-wal-checkpointy-pamiec.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
