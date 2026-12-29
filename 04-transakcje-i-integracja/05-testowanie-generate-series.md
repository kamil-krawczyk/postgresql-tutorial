---
id: "5"
title: "Testowanie schematu, zapytań i realistyczne dane"
difficulty: "intermediate"
section: "04-transakcje-i-integracja"
prerequisites:
  - "04-transakcje-i-integracja/04-migracje-zero-downtime.md"
---

# 5. Testowanie schematu, zapytań i realistyczne dane

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [4. Migracje schematu i bezpieczna ewolucja bazy](04-migracje-zero-downtime.md)
- **Cele nauki:**
  1. Generować w SQL setki tysięcy wierszy zbliżonych do produkcyjnych (z rozkładem nierównomiernym i `NULL`-ami) za pomocą **`generate_series`**.
  2. Testować migracje (`up` → `down` → `up`) na PostgreSQL 17 w kontenerze Podmana.
  3. Izolować równoległe testy integracyjne w Go (transakcja z `Rollback` vs osobna baza z `TEMPLATE`).

---

Zapytanie przetestowane na 6 wierszach działa szybko nawet bez indeksów i z iloczynem kartezjańskim trzech tabel. Problem widać dopiero przy setkach tysięcy rekordów. Taką ilość danych można wygenerować w samym PostgreSQL w kilka sekund.

Bazy testowe często powstają przypadkiem: z kilku ręcznie wpisanych wierszy i tego, co zostało po klikaniu w aplikacji. Testy przechodzą, przegląd kodu też, a po kilku miesiącach na produkcji ten sam endpoint przekracza limit czasu. Podobnie z migracjami: skrypt `down`, którego nikt nie uruchomił przed awarią, może nie zadziałać właśnie wtedy, gdy jest potrzebny, a atrapa bazy w teście nie zauważy literówki w nazwie kolumny. W module wygenerujesz dane o nierównomiernym rozkładzie, uzupełnisz nimi luki na osi czasu raportu i ustawisz testy na prawdziwym serwerze, z migracjami w obie strony i odizolowanymi od siebie przypadkami. Chodzi o to, żeby błąd wyszedł na laptopie lub w CI, gdzie poprawka jest tania.

## 1. Jak działa `generate_series`: realistyczny rozkład danych (nie tylko płaski `random()`!)

Funkcja tablicowa **`generate_series(start, stop [, step])`** zwraca ciąg liczb lub znaczników czasu `timestamptz`.

W najprostszym użyciu `SELECT * FROM generate_series(1, 5)` daje pięć wierszy z liczbami od 1 do 5. Po dołożeniu `INSERT ... SELECT` każdy taki wiersz staje się jednym wierszem tabeli, a wartości kolumn wylicza się z numeru `gs`: reszta z dzielenia (`gs % 300`) rozdziela próbki między 300 pojazdów, a `gs * INTERVAL '15 seconds'` rozkłada je w czasie.

> **Pułapka (zbyt równomierne dane testowe oszukują planer):** w rzeczywistych danych niewiele głównych linii ma większość kursów i komunikatów, część pomiarów ma `NULL`, a opóźnienia skupiają się wokół zera, z rzadkimi dużymi wartościami. Od tego rozkładu zależy wybór planu: indeks opłaca się dla rzadkiej linii, a dla najpopularniejszej może nie. Po wygenerowaniu danych wywołaj **`ANALYZE`**, bo bez aktualnych statystyk planer zgaduje.

Skrypt ładuje **100 000 pozycji GPS** do partycjonowanej tabeli `sip.pozycje_pojazdow`, z większością ruchu na głównych liniach. Jeśli dane mają być za każdym razem takie same, poprzedź go wywołaniem `SELECT setseed(0.42);` w tej samej sesji:

```sql
INSERT INTO sip.pozycje_pojazdow (pojazd_id, linia_id, zarejestrowano_o, opoznienie_sec)
SELECT
    (gs % 300) + 1 AS pojazd_id,
    -- Skośny rozkład: 70% próbek wpada na 3 najpopularniejsze linie (1..3), 30% na linie 4..20!
    CASE WHEN random() < 0.70
         THEN (floor(random() * 3)::int + 1)
         ELSE (floor(random() * 17)::int + 4)
    END AS linia_id,
    TIMESTAMPTZ '2026-12-01 00:00:00+00' + (gs * INTERVAL '15 seconds') AS zarejestrowano_o,
    -- Większość pojazdów jedzie punktualnie (-30..+90 s), 5% stoi w dużym korku (+300..+900 s):
    CASE WHEN random() < 0.95
         THEN floor(random() * 120)::int - 30
         ELSE floor(random() * 600)::int + 300
    END AS opoznienie_sec
FROM generate_series(1, 100000) AS gs;

-- Obowiązkowe przeliczenie statystyk tuż po masowym INSERT!
ANALYZE sip.pozycje_pojazdow;
```

Rozkład ustawiają dwa wyrażenia `CASE`. Każde losuje liczbę od 0 do 1 i według progu wybiera gałąź, więc około 70% próbek trafia na linie 1–3, a około 5% dostaje duże opóźnienie. `random()` jest tu wywoływane osobno w każdym miejscu, dlatego obie cechy nie zależą od siebie.

Funkcja `generate_series` na datach przydaje się też w zapytaniach produkcyjnych, np. do wygenerowania **pełnej osi godzin lub dni bez dziur** na wykresie (gdy między `02:00` a `03:00` w nocy nie było żadnego kursu, zwykły `GROUP BY` pominąłby godzinę `02:00`, a `LEFT JOIN` do `generate_series` pokaże tam `0`). Licznik to `count(wk.id)`, a nie `count(*)`, bo dla godziny bez kursów `LEFT JOIN` i tak daje jeden wiersz z `NULL`-ami:

```sql
SELECT
    godzina,
    count(wk.id) AS liczba_kursow
FROM generate_series(
    TIMESTAMPTZ '2026-12-19 06:00:00+00',
    TIMESTAMPTZ '2026-12-19 10:00:00+00',
    INTERVAL '1 hour'
) AS godzina
LEFT JOIN sip.wykonane_kursy wk
       ON wk.odjazd_o >= godzina AND wk.odjazd_o < godzina + INTERVAL '1 hour'
GROUP BY godzina
ORDER BY godzina;
```

Na danych startowych wszystkie 6 kursów przypada na godzinę ósmą, a pozostałe godziny widać z zerem:

```text
        godzina         | liczba_kursow
------------------------+---------------
 2026-12-19 06:00:00+00 |             0
 2026-12-19 07:00:00+00 |             0
 2026-12-19 08:00:00+00 |             6
 2026-12-19 09:00:00+00 |             0
 2026-12-19 10:00:00+00 |             0
(5 rows)
```

## 2. Jak testować repozytoria SQL i migracje w Go + Podman

**Mock** (atrapa bazy, która udaje jej odpowiedzi) warstwy SQL sprawdza tylko, że kod wysłał oczekiwany napis. Nie wykryje literówki w nazwie kolumny ani naruszenia więzu `EXCLUDE USING gist`. Dlatego testy repozytorium uruchamia się na prawdziwym serwerze. W połączeniu z Podmanem (`testcontainers-go`, biblioteką, która z kodu testu uruchamia i usuwa kontenery, poznaną w [module 4 części 2 tutorialu Podman i Kubernetes](../../podman-kubernetes-tutorial/02-compose/04-testy-debug-dev.md)) pakiet z zapytaniami testujesz na PostgreSQL 17:

1. **Test schodkowy migracji w CI (`up → down → up`):** uruchom migracje do najnowszej wersji, cofnij ostatnią migrację (`down 1`) i zastosuj ją ponownie (`up`). Test wykryje np. pozostawiony typ lub widok zależny. Nie sprawdzi jednak utraty danych: `down`, które usuwa kolumnę, usuwa też wszystko, co do niej zapisano, dlatego na produkcji częściej naprawia się błąd kolejną migracją.
2. **Szybka izolacja dziesiątek testów integracyjnych w jednym kontenerze:** uruchamianie osobnego kontenera PostgreSQL dla każdego z 80 testów trwałoby długo. Zamiast tego uruchom **jeden** kontener na pakiet, wgraj migracje raz do bazy wzorcowej `sip_template`, a dla każdego równoległego testu `t.Parallel()` klonuj bazę jednym poleceniem. `TEMPLATE` kopiuje pliki bazy wzorcowej razem ze schematem i danymi, więc nie trzeba powtarzać migracji. Czas zależy od rozmiaru wzorca i dysku (od kilkudziesięciu do kilkuset milisekund), a w trakcie kopiowania nikt nie może być połączony z bazą wzorcową (inaczej dostaniesz `source database "sip_template" is being accessed by other users`):
   ```sql
   CREATE DATABASE sip_test_42 TEMPLATE sip_template;
   ```
   (Dla testów, które nie zarządzają własnymi `COMMIT` wewnątrz badanego kodu, szybsze jest wykonanie testu na pojedynczym `pgx.Tx` zakończonym `defer tx.Rollback(ctx)`. Taki test nie sprawdzi więzów odroczonych do `COMMIT` ani `NOTIFY`, a `now()` zwraca w nim stale tę samą chwilę).

## Ćwiczenia

1. **Test więzów integralności:** dlaczego oprócz testów poprawnego przebiegu (*happy path*) w testach integracyjnych repozytorium warto napisać osobne przypadki testowe celowo próbujące złamać `CHECK (num_nonnulls(...) = 1)` oraz `EXCLUDE USING gist`?
2. **Generowanie serii przystanków na trasie:** używając `generate_series(1, 20)`, napisz pojedynczy `INSERT ... SELECT`, który utworzy 20 testowych przystanków o kodach `'TEST-01'` .. `'TEST-20'` (`lpad`).

<details><summary>Rozwiązania referencyjne</summary>

1. Więzy pilnują reguł domeny, a warstwa Go mapuje zwracane przez nie kody `SQLSTATE` (`23514` dla `CHECK`, `23P01` dla `EXCLUDE`, `23505` dla `UNIQUE`) na błędy domenowe (np. `ErrScheduleOverlap` → HTTP `409`). Test negatywny wykryje usunięcie więzu w późniejszej migracji oraz błąd w mapowaniu kodów.
2. Funkcja `lpad(gs::text, 2, '0')` uzupełnia zera wiodące:
   ```sql
   INSERT INTO sip.przystanki (kod, nazwa, dzielnica)
   SELECT
       'TEST-' || lpad(gs::text, 2, '0'),
       'Przystanek Testowy ' || gs,
       'Mokotów'
   FROM generate_series(1, 20) AS gs;
   ```

</details>

## Ściągawka

| Potrzeba testowa | Rozwiązanie w PostgreSQL 17 |
|---|---|
| Szybkie 100 tys.+ wierszy z rozkładem czasu | `INSERT ... SELECT ... FROM generate_series(1, 100000)` + `ANALYZE` |
| Oś czasu bez brakujących godzin/dni w raporcie | `generate_series(od, do, INTERVAL '1 hour') LEFT JOIN dane ...` |
| Osobna baza dla każdego testu `t.Parallel()` | `CREATE DATABASE test_xyz TEMPLATE sip_template;` |
| Weryfikacja jakości migracji w CI | Pełny przebieg `migrate up` → `migrate down 1` → `migrate up` |

## Podsumowanie

1. Przed oceną planu w `EXPLAIN (ANALYZE, BUFFERS)` wygeneruj dane o nierównomiernym rozkładzie za pomocą `generate_series` i odśwież statystyki poleceniem `ANALYZE`.
2. Wykorzystuj `generate_series` także w produkcyjnych zapytaniach raportowych do wypełniania pustych przedziałów na osi czasu.
3. Testuj repozytoria Go na PostgreSQL 17 w Podmanie, a dla testów równoległych klonuj bazę z `TEMPLATE`.

<!-- nawigacja -->

---

**Poprzedni moduł:** [4. Migracje schematu i bezpieczna ewolucja bazy](04-migracje-zero-downtime.md) · **Następny moduł:** [6. Współpraca aplikacji (Go) z PostgreSQL](06-integracja-go-pgx-sqlc.md) · [Spis treści](../README.md#część-4-transakcje-migracje-i-integracja-z-go)
