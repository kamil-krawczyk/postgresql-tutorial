---
id: "10"
title: "Modelowanie tras, wariantów, kursów i przesiadek"
difficulty: "advanced"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/09-wersjonowanie-audyt.md"
---

# 10. Modelowanie tras, wariantów, kursów i przesiadek

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [9. Wersjonowanie rozkładów, dane historyczne i audyt](09-wersjonowanie-audyt.md)
- **Cele nauki:**
  1. Połączyć cztery poziomy domeny SIP/GTFS: **`linie` → `warianty_trasy` (+ `wariant_przystanki`) → `kursy` → `czasy_przystankow`**.
  2. Obsługiwać kursy nocne przechodzące przez północ za pomocą typu **`interval`** (`24:02:00`, `25:15:00` względem początku doby rozkładowej).
  3. Oddzielać **rozkład planowany** od **wykonania i prognoz real-time**.

---

W tym module łączymy poprzednie elementy w model rozkładu jazdy i dodajemy przypadki, które sprawiają w nim najwięcej kłopotów: kursy zaczynające się o `23:50` i kończące o `00:35` następnego dnia, kursy zjazdowe do zajezdni oraz współistnienie statycznego rozkładu jazdy z dynamicznymi opóźnieniami GPS.

Potoczne „linia 175 o 8:15” to w rzeczywistości kilka różnych rzeczy naraz: numer widziany na słupku, konkretna droga przez miasto, pojedynczy przejazd w dane dni i godzina na konkretnym przystanku. Każda zmienia się niezależnie od pozostałych. Objazd zmienia drogę, ale nie numer; wakacje zmieniają liczbę przejazdów, ale nie drogę. Dlatego każda dostaje własną tabelę.

Gdy te pojęcia trafią do jednej tabeli, skutki wychodzą przy pierwszej zmianie: objazd trzeba poprawiać w setkach wierszy, kurs po północy sortuje się przed wieczornym, a dzisiejsze opóźnienie nadpisuje rozkład na jutro. Przejdziesz więc od linii do godziny na konkretnym słupku, rozwiążesz problem północy i zmiany czasu, a na końcu oddzielisz to, co zaplanowane, od tego, co faktycznie się wydarzyło.

## 1. Czteropoziomowa hierarchia SIP: `Linia` ≠ `Wariant` ≠ `Kurs` ≠ `Stop Time`

```mermaid
erDiagram
    LINIA ||--|{ WARIANT_TRASY : "ma kierunki i przebiegi"
    WARIANT_TRASY ||--|{ WARIANT_PRZYSTANKI : "szablon przystankow"
    WARIANT_TRASY ||--o{ KURS : "realizowany przez"
    KALENDARZ ||--o{ KURS : "dni kursowania"
    KURS ||--|{ CZASY_PRZYSTANKOW : "konkretne godziny (interval)"
    PRZYSTANEK ||--o{ CZASY_PRZYSTANKOW : "odjazd z przystanku"
```

Czytaj od lewej: linia ma warianty, wariant ma swój wzorzec przystanków i jest realizowany przez wiele kursów, a każdy kurs ma własne godziny na kolejnych przystankach i przypisany kalendarz z modułu 8.

Dlaczego każdy z tych czterech poziomów w [`sql/01-sip-pelny-schemat.sql`](sql/01-sip-pelny-schemat.sql) jest potrzebny?

1. **`sip.linie` (`175`, `9`, `N32`):** numer widoczny dla pasażera, przypisany do przewoźnika.
2. **`sip.warianty_trasy` + `sip.wariant_przystanki`:** konkretna sekwencja słupków przystankowych. Jedna linia `175` ma zazwyczaj 4–8 wariantów: *tam*, *powrót*, *kurs skrócony z Lotniska tylko do Placu Narutowicza* oraz *zjazd do Zajezdni Południe*. Dzięki wydzieleniu wariantu to, co wspólne dla przebiegu (kierunek, dystanse, później geometrię), zapisujesz raz, a nie w każdym z 300 dziennych kursów.
3. **`sip.kursy` (w GTFS: `trips`):** jeden fizyczny przejazd pojazdu realizujący wskazany `wariant_id` w dni określone przez `kalendarz_id` (np. kurs `N32-2350` w dni robocze).
4. **`sip.czasy_przystankow` (w GTFS: `stop_times`):** planowany `przyjazd` i `odjazd` danego kursu na każdym kolejnym przystanku (`PRIMARY KEY (kurs_id, kolejnosc)`).

## 2. Zagadka północy: dlaczego `time` zawodzi, a `interval` wygrywa?

Nocny autobus **`N32`** z naszego schematu rusza z Dworca Centralnego w piątek o **`23:50`**, o `00:02` odjeżdża z przystanku Plac Narutowicza, a o `00:35` dociera na Lotnisko Chopina.

> **Pułapka (typ `time` psuje kursy nocne):** gdyby kolumny `przyjazd` i `odjazd` miały typ `time` (zakres `00:00:00`–`24:00:00`), drugi przystanek miałby wartość `'00:02:00'`, która jest **mniejsza** niż `'23:50:00'` na pierwszym przystanku. Zepsułoby to sortowanie `ORDER BY odjazd`, odejmowanie czasów przejazdu i `CHECK (odjazd >= przyjazd)` przy postoju przez północ. Ponadto kurs z piątku nocy należący jeszcze do **piątkowej doby rozkładowej** (kalendarza piątkowego) pomyliłby się z porannym rozkładem sobotnim.

Dlatego, wzorem standardu GTFS, `czasy_przystankow` przechowuje godziny jako **przesunięcie czasu (`interval`) od początku doby rozkładowej** (np. `INTERVAL '23:50:00'`, `INTERVAL '24:02:00'`, `INTERVAL '24:35:00'`):

```sql
-- Sprawdźmy kurs nocny N32-2350 (kurs_id = 1) z naszego sql/01-sip-pelny-schemat.sql
-- dla doby rozkładowej 2026-12-18 (piątek):
SELECT
    cp.kolejnosc,
    p.nazwa AS przystanek,
    cp.odjazd AS czas_rozkladowy,
    (DATE '2026-12-18' + TIME '12:00') AT TIME ZONE 'Europe/Warsaw'
        - INTERVAL '12 hours' + cp.odjazd AS realny_czas_zegarowy
FROM sip.czasy_przystankow cp
JOIN sip.przystanki p ON p.id = cp.przystanek_id
WHERE cp.kurs_id = 1
ORDER BY cp.kolejnosc;
```

`AT TIME ZONE 'Europe/Warsaw'` zastosowane do daty z godziną (bez strefy) znaczy „potraktuj to jako czas warszawski” i zwraca konkretny moment (`timestamptz`). Od niego odejmujemy 12 godzin i dodajemy przesunięcie z rozkładu.

Godziny w ostatniej kolumnie zobaczysz w strefie swojej sesji. Po `SET timezone = 'Europe/Warsaw';` pierwszy odjazd to `2026-12-18 23:50:00+01`, a w sesji ze strefą `UTC` ten sam moment wygląda jak `22:50:00+00`.

Efekt:

- `INTERVAL '24:35:00' - INTERVAL '23:50:00'` daje `00:45:00`,
- dodanie `cp.odjazd` do początku konkretnej doby w strefie `Europe/Warsaw` daje pełny `timestamptz` następnego dnia (`2026-12-19 00:35:00+01`).

> **Pułapka (zmiana czasu):** początkiem doby w zapytaniu jest „południe minus 12 godzin”, jak w GTFS, a nie północ. W zwykłe dni to ten sam moment, ale gdy przestawia się zegary, dodawanie do północy przesuwa godziny o jedną: dla 25 października 2026 r. północ + `08:00:00` to w Warszawie 7:00, a dla 29 marca 2026 r. 9:00. Od południa wychodzi w oba dni 8:00.

## 3. Żelazna granica: Plan (statyczny) vs Wykonanie / Real-Time (dynamiczny)

Kiedy autobus `BUS-102` stoi w korku i ma `+240` sekund opóźnienia, nasuwa się pomysł: *„zróbmy `UPDATE sip.czasy_przystankow SET odjazd = odjazd + '4 minutes'`”*.

Wygląda to na najprostszy sposób, żeby tablice przystankowe pokazywały prawdę. **Nie nadpisuj tabeli planowanego rozkładu danymi real-time:**

1. Znika oryginalny plan, więc nie da się policzyć opóźnienia, z którego rozlicza się przewoźnika.
2. Zmienia się rozkład na wszystkie pozostałe dni korzystające z tego samego `kurs_id`.
3. Tabela, z której czytają wszyscy pasażerowie, dostaje stały strumień `UPDATE`, a każdy zostawia starą wersję wiersza do sprzątnięcia.

Dane dynamiczne trzymaj w osobnych strukturach:

- surowy strumień telemetrii w partycjonowanej tabeli **`sip.pozycje_pojazdow`** (lub wykonanych odjazdów `sip.wykonane_kursy`),
- aktualną prognozę dla tablic przystankowych wyliczaj jako `planowany_odjazd + prognozowane_opoznienie` (bieżące opóźnienia aktywnych kursów często trzyma się w pamięci usługi lub w Redisie).

## Ćwiczenia

1. **Tabliczka najbliższych odjazdów z przystanku:** napisz zapytanie SQL zwracające najbliższe planowane odjazdy z przystanku `Plac Narutowicza` (`przystanek_id = 3`) wraz z numerem linii i kierunkiem wariantu, posortowane po godzinie odjazdu.
2. **Przesiadki w węźle (`transfers`):** pasażer wysiada na `Dworcu Centralnym 01` (`id = 8`, słupek na Peronie 1) i chce przesiąść się na słupek `Dworzec Centralny 02` (`id = 9`). Jak zamodelujesz tabelę minimalnych czasów przejścia pieszego między słupkami lub peronami w dużym węźle przesiadkowym?

<details><summary>Rozwiązania referencyjne</summary>

1. Łączymy `czasy_przystankow → kursy → warianty_trasy → linie`, filtrując po zaindeksowanym `przystanek_id`:
   ```sql
   SELECT l.numer, w.kierunek, cp.odjazd
   FROM sip.czasy_przystankow cp
   JOIN sip.kursy k ON k.id = cp.kurs_id
   JOIN sip.warianty_trasy w ON w.id = k.wariant_id
   JOIN sip.linie l ON l.id = w.linia_id
   WHERE cp.przystanek_id = 3
   ORDER BY cp.odjazd;
   ```

   To cały rozkład przystanku, niezależny od dnia. Do „najbliższych odjazdów” brakuje jeszcze trzech rzeczy: wyboru kalendarzy obowiązujących danego dnia (zapytanie z modułu 8), porównania czasu odjazdu z bieżącą godziną oraz `LIMIT`. Tuż po północy trzeba sprawdzić dwie doby rozkładowe, bo kurs z `24:02` należy do kalendarza z poprzedniego dnia.
2. Podobnie jak w tabeli `transfers` z GTFS każdy wiersz opisuje jedno przejście w jednym kierunku:
   ```sql
   CREATE TABLE sip.przesiadki (
       z_przystanku_id   bigint NOT NULL REFERENCES sip.przystanki(id),
       do_przystanku_id  bigint NOT NULL REFERENCES sip.przystanki(id),
       min_czas_sec      smallint NOT NULL CHECK (min_czas_sec >= 0),
       dostepna_wozek    boolean NOT NULL DEFAULT true,
       PRIMARY KEY (z_przystanku_id, do_przystanku_id)
   );
   ```

</details>

## Ściągawka

| Encja w modelu SIP | Odpowiednik GTFS | Za co odpowiada |
|---|---|---|
| `sip.linie` | `routes` | Numer, typ środka transportu (`autobus`/`tramwaj`), przewoźnik |
| `sip.warianty_trasy` + `wariant_przystanki` | rozszerzone `shapes` / `patterns` | Konkretny kierunek i uporządkowana lista przystanków |
| `sip.kursy` | `trips` | Pojedynczy przejazd pojazdu wg wariantu i kalendarza |
| `sip.czasy_przystankow` | `stop_times` | Planowane `przyjazd`/`odjazd` jako **`interval`** (`00:00`..`28:00+`) |
| `sip.pozycje_pojazdow` / `wykonane_kursy` | GTFS-Realtime (`VehiclePositions`/`TripUpdates`) | Oddzielona telemetria i faktyczne opóźnienia |

## Podsumowanie

1. Rozdzielenie `linie → warianty_trasy → kursy → czasy_przystankow` usuwa powtórzenia sekwencji przystanków i pozwala opisać warianty skrócone, objazdy oraz pętle okrężne.
2. Zapisuj godziny rozkładowe jako `interval` od początku doby komunikacyjnej — kursy przechodzące przez północ (`24:02:00`, `25:15:00`) sortują się i odejmują bez dodatkowych warunków. Przy przeliczaniu na godzinę zegarową licz od południa minus 12 godzin.
3. Nie zmieniaj planowanych godzin odjazdów bieżącymi opóźnieniami GPS — trzymaj plan i wykonanie w osobnych tabelach.

<!-- nawigacja -->

---

**Poprzedni moduł:** [9. Wersjonowanie rozkładów, dane historyczne i audyt](09-wersjonowanie-audyt.md) · **Następny moduł:** [11. Praktyczne wprowadzenie do PostGIS dla aplikacji](11-postgis.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
