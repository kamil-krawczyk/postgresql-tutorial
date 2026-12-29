---
id: "9"
title: "Wysoka dostępność (HA) i failover z Patroni"
difficulty: "advanced"
section: "05-internals-i-ha"
prerequisites:
  - "05-internals-i-ha/08-backup-pitr-pgbackrest.md"
---

# 9. Wysoka dostępność (HA) i failover z Patroni

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [8. Fizyczny backup i PITR (*Point-in-Time Recovery*)](08-backup-pitr-pgbackrest.md)
- **Cele nauki:**
  1. Zrozumieć architekturę **HA** z PostgreSQL, **Patroni**, **etcd** i **HAProxy**.
  2. Rozróżniać planowany ***switchover*** od awaryjnego ***failover*** i rozumieć mechanizm wyboru lidera oparty na kluczu TTL w DCS (`etcd`).
  3. Rozumieć ***split-brain***, rolę ***fencing*** (watchdog / demote) oraz kierowanie ruchu `read-write` i `read-only` po przełączeniu.

---

Sama replikacja strumieniowa z modułu 7 **nie daje jeszcze wysokiej dostępności (HA)**. Gdy Primary przestanie działać, replika sama nie przejmie jego roli. Skrypt, który promuje ją po nieudanym `ping`, jest groźny: przy awarii sieci stary Primary nadal działa i powstają **dwa serwery przyjmujące zapisy (*split-brain*)**. Ich danych nie da się potem automatycznie połączyć.

Przełączanie ręczne oznacza, że ktoś musi w środku nocy odebrać alert, ocenić, czy stary serwer naprawdę nie działa, wypromować replikę i przepiąć aplikację. To trwa, a pomyłka w drugim kroku kończy się rozjechanymi danymi. W module poznasz układ, który robi to sam: kto wybiera nowego lidera, jak stary zostaje odcięty od zapisów, dokąd łączy się aplikacja i czym różni się przełączenie planowane od awaryjnego. Dowiesz się też, ile danych można przy tym stracić i czym płaci się za to, żeby nie stracić potwierdzonych. Nawet jeśli klastrem zarządza ktoś inny, twoja aplikacja musi przetrwać zerwane połączenia i powtórzyć przerwane transakcje.

## 1. Jak to działa: architektura HA z Patroni, `etcd` i HAProxy

Często używanym rozwiązaniem jest **Patroni**: agent, który działa obok każdej instancji PostgreSQL i uzgadnia wybór lidera za pomocą rozproszonego magazynu konsensusu **DCS** (*Distributed Configuration Store*, np. 3-węzłowy klaster **`etcd`** oparty na algorytmie Raft).

Podział ról jest taki: PostgreSQL przechowuje dane i replikuje WAL, Patroni decyduje, która instancja jest liderem, `etcd` przechowuje tę decyzję tak, żeby wszyscy widzieli tę samą, a HAProxy kieruje połączenia aplikacji tam, gdzie wskazuje Patroni. Przejście roli lidera na inny węzeł po awarii to **failover**, a nadanie replice roli serwera głównego to **promocja**.

```mermaid
flowchart TD
    APP["Aplikacja Go (pgxpool)"] -->|"5000 (RW), 5001 (RO)"| VIP["Wspólny adres IP (keepalived)"]
    VIP --> HAP1["HAProxy 1 (aktywny)"]
    VIP -.->|"po awarii HAProxy 1"| HAP2["HAProxy 2 (zapasowy)"]
    HAP1 -->|"GET /primary -> 200"| P1["Patroni + PG 17 (Primary)"]
    HAP1 -->|"GET /replica -> 200"| P2["Patroni + PG 17 (Replica)"]
    HAP2 -.-> P1
    HAP2 -.-> P2
    P1 <-->|"odświeżanie klucza lidera (TTL 30s)"| ETCD["Klaster etcd (3 węzły, Raft)"]
    P2 <-->|"obserwacja klucza lidera"| ETCD
    P1 -->|"Streaming Replication (WAL)"| P2
```

HAProxy są dwa, bo pojedynczy byłby nowym punktem awarii: baza by działała, a aplikacja nie miałaby do niej drogi. Oba mają tę samą konfigurację, a `keepalived` przenosi wspólny adres IP na działający. Można też obejść się bez HAProxy: `pgx` przyjmuje w DSN listę hostów z `target_session_attrs=read-write` i sam szuka lidera.

`etcd` potrzebuje co najmniej **trzech** węzłów. Algorytm Raft wymaga większości (*quorum* = $\lfloor N/2 \rfloor + 1$):
- W klastrze 3-węzłowym utrata 1 węzła zostawia 2/3 (jest quorum → klaster działa).
- W klastrze 2-węzłowym utrata 1 węzła zostawia 1/2 (brak większości → klaster nie może bezpiecznie podjąć decyzji).

## 2. Jak Patroni chroni przed *split-brain* (*leader lock* i *fencing*)

Zasada przypomina dzierżawę: liderem jest ten, kto trzyma w `etcd` klucz o ograniczonym czasie życia i zdąży go odnowić. Kto nie może odnowić klucza, musi przestać przyjmować zapisy, zanim ktoś inny go przejmie. **Fencing** to właśnie pewne odcięcie starego lidera od zapisów.

Patroni utrzymuje w `etcd` klucz lidera z czasem wygaśnięcia **`ttl` (np. `30s`)** i odświeża go co `loop_wait` (np. `10s`):
1. **Gdy Primary traci łączność z `etcd`** (np. izolacja sieciowa), nie potrafi odświeżyć swojego klucza lidera.
2. Zanim TTL wygaśnie, Patroni na odizolowanym Primary **samodzielnie degraduje swój PostgreSQL do trybu `read-only`** (demote) — a jeśli proces Patroni się zawiesił, **`watchdog` (`/dev/watchdog`)** restartuje maszynę, zanim jakakolwiek replika przejmie rolę lidera.
3. Po wygaśnięciu TTL repliki próbują przejąć klucz lidera. Może to zrobić replika, która ma **najwięcej WAL** (najmniejsza utrata danych) i której opóźnienie nie przekracza `maximum_lag_on_failover`, np. `1 MB`. Taka replika zostaje nowym Primary.
4. **Gdy niedostępny jest cały `etcd`**, żaden węzeł nie może przedłużyć klucza i Primary też przechodzi w tryb `read-only`, choć sama baza działa. Dlatego `etcd` wymaga takiej samej opieki jak baza. Opcja `failsafe_mode` pozwala Primary działać dalej, jeśli widzi wszystkie pozostałe węzły Patroni.

> **Ważne o środowisku:** `watchdog` (`/dev/watchdog`) wymaga dostępu do urządzenia w jądrze Linuksa. Testowy klaster w kontenerach Podmana na macOS uruchomisz bez niego (`watchdog.mode: off`), a na produkcyjnych serwerach włącz `watchdog.mode: automatic` lub `required` *(opisane na podstawie dokumentacji Patroni)*.

## 3. Routing ruchu w HAProxy (`GET /primary` i `GET /replica`)

Aplikacja Go nie powinna wiedzieć, który serwer jest w tej chwili liderem. Patroni wystawia na każdym węźle REST API (domyślnie port `8008`):
- `GET /primary` zwraca **`200 OK`** tylko na aktualnym liderze (`503` na replikach).
- `GET /replica` zwraca **`200 OK`** na działających replikach (`503` na liderze).

Konfiguracja **HAProxy**:

```haproxy
listen postgres_rw
    bind *:5000
    option httpchk GET /primary
    http-check expect status 200
    default-server inter 3s fall 3 rise 2 on-marked-down shutdown-sessions
    server pg1 pg1:5432 maxconn 100 check port 8008
    server pg2 pg2:5432 maxconn 100 check port 8008

listen postgres_ro
    bind *:5001
    option httpchk GET /replica
    http-check expect status 200
    default-server inter 3s fall 3 rise 2 on-marked-down shutdown-sessions
    server pg1 pg1:5432 maxconn 100 check port 8008
    server pg2 pg2:5432 maxconn 100 check port 8008
```

Zgodnie z linią `default-server` HAProxy sprawdza każdy węzeł co 3 sekundy (`inter`), uznaje go za niedostępny po trzech nieudanych próbach (`fall`), a za przywrócony po dwóch udanych (`rise`). Sprawdzenie idzie na port API Patroniego (`check port 8008`), a ruch na port bazy.

Bez opcji **`on-marked-down shutdown-sessions`** istniejące połączenia TCP z `pgxpool` do starego lidera mogłyby trwać jeszcze wiele minut po failoverze. Z tą opcją HAProxy zamyka je po wykryciu zmiany (tu po trzech nieudanych sprawdzeniach co 3 s), a `pgxpool` (lub PgBouncer) otwiera nowe do nowego lidera. Transakcje w toku kończą się błędem i aplikacja musi je ponowić.

## 4. *Switchover* vs *Failover* — codzienna operacja z `patronictl`

Obie operacje kończą się zmianą lidera, ale różnią się tym, co da się zagwarantować. Przy planowanym przełączeniu stary lider działa i może przekazać cały dziennik. Po awarii nie ma go o co zapytać.

- ***Switchover* (planowany):** służy do aktualizacji systemu operacyjnego czy zmiany sprzętu. Patroni zatrzymuje zapisy na starym liderze, czeka, aż wybrana replika odbierze cały WAL (**bez utraty danych**), przekazuje jej rolę lidera i uruchamia starego lidera jako replikę (w razie potrzeby przez `pg_rewind`, narzędzie, które cofa w jego plikach zmiany, których nowy lider nie ma, zamiast kopiować całą bazę od nowa). Zapisy są przez ten czas niedostępne, zwykle kilka–kilkanaście sekund.
- ***Failover* (awaryjny):** następuje automatycznie po awarii lidera (lub ręcznie przez `patronictl failover`). Przy replikacji asynchronicznej giną transakcje, których replika nie odebrała, najwyżej ok. `maximum_lag_on_failover`. Przed utratą potwierdzonych transakcji chroni tryb `synchronous_mode: true`, kosztem dłuższego `COMMIT`.

Podstawowe polecenia `patronictl`:

```console
# Podgląd stanu klastra (lider, repliki, lag w MB, timeline):
$ patronictl -c /etc/patroni/patroni.yml list

# Planowane przełączenie lidera bez utraty danych:
$ patronictl -c /etc/patroni/patroni.yml switchover --leader pg1 --candidate pg2
```

W starszych wersjach Patroni opcja nazywała się `--master`; wersja 4 już jej nie przyjmuje.

## Ćwiczenia

1. Dlaczego w klastrze HA z Patroni nie wolno stawiać `etcd` na dwóch serwerach?
2. Co się stanie po failoverze z istniejącymi połączeniami w `pgxpool` aplikacji Go, jeśli w konfiguracji HAProxy zabraknie `on-marked-down shutdown-sessions`?

<details><summary>Rozwiązania referencyjne</summary>

1. `etcd` wymaga większości (*quorum* > 50%) do zatwierdzania zapisów i utrzymania blokady lidera. Dla 2 węzłów większość to 2, więc awaria **jednego** węzła (którą HA miało przetrwać) odbiera quorum całemu klastrowi. Na produkcji minimum to **3** (toleruje awarię 1 węzła) lub **5** (toleruje awarię 2 węzłów).
2. HAProxy przestanie wysyłać *nowe* połączenia na stary węzeł, ale pozostawi otwarte istniejące sesje TCP. `pgxpool` utrzymuje połączenia w puli, więc aplikacja może nadal wysyłać zapytania `INSERT`/`UPDATE` na zdegradowanego byłego lidera (otrzymując błędy `cannot execute UPDATE in a read-only transaction`) do czasu wygaśnięcia połączenia (`MaxConnLifetime`). `on-marked-down shutdown-sessions` zrywa stare połączenia, a `pgxpool` automatycznie łączy się z nowym liderem.

</details>

## Ściągawka

| Komponent / pojęcie | Rola w klastrze HA |
|---|---|
| Patroni | Orkiestracja lider/replika, `pg_rewind`, API HTTP `:8008` |
| `etcd` (3 węzły) | Konsensus Raft i rozproszony klucz lidera z TTL |
| Linux `watchdog` | *Fencing*: restart maszyny, na której zawiesił się stary lider (ochrona przed *split-brain*) |
| HAProxy + `on-marked-down shutdown-sessions` | Routing RW (`:5000`) i RO (`:5001`) ze zrywaniem starych sesji |
| `patronictl switchover` | Planowane przełączenie lidera bez utraty danych (RPO = 0) |

## Podsumowanie

1. HA w PostgreSQL wymaga automatycznego wyboru lidera w oparciu o konsensus (`etcd` + Patroni) i ochrony przed *split-brain* (*fencing*).
2. HAProxy odpytujący `/primary` i `/replica` z opcją `on-marked-down shutdown-sessions` ukrywa topologię klastra przed aplikacją Go.
3. Regularnie ćwicz *switchover* i *failover*. Awarię lidera i ręczną promocję repliki przećwiczysz w [Lab 3 części 6](../06-rozszerzenia-i-laboratoria/07-lab-failover-i-pitr.md).

<!-- nawigacja -->

---

**Poprzedni moduł:** [8. Fizyczny backup i PITR (*Point-in-Time Recovery*)](08-backup-pitr-pgbackrest.md) · **Następny moduł:** [10. Aktualizacje major-version i hardening](10-upgrades-hardening.md) · [Spis treści](../README.md#część-5-internals-wysoka-dostępność-i-diagnostyka)
