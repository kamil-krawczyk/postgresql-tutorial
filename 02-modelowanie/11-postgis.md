---
id: "11"
title: "Praktyczne wprowadzenie do PostGIS dla aplikacji"
difficulty: "intermediate"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/10-trasy-warianty-kursy-sip.md"
---

# 11. Praktyczne wprowadzenie do PostGIS dla aplikacji

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [10. Modelowanie tras, wariantów, kursów i przesiadek](10-trasy-warianty-kursy-sip.md)
- **Cele nauki:**
  1. Wybierać między typem **`geography(Point, 4326)`** (odległości w **metrach** po sferoidzie Ziemi) a `geometry` (układ płaski).
  2. Modelować trzy podstawowe kształty SIP: **`Point`** (słupek przystankowy / pojazd GPS), **`LineString`** (kształt trasy po ulicach) i **`Polygon`** (strefa biletowa).
  3. Pisać zapytania przestrzenne wykorzystujące indeks **`GiST`** (`ST_DWithin`, operator KNN `<->`), unikając pułapki `lon`/`lat`.

---

Pasażer pyta aplikację: *„pokaż 5 najbliższych przystanków w promieniu 400 metrów”*, a dyspozytor pyta: *„czy autobus `BUS-102` nie zjechał o więcej niż 80 metrów od zaplanowanej trasy objazdu?”*. Odległość na kuli można policzyć samemu (wzór Haversine'a), ale trzeba to zrobić dla każdego przystanku w tabeli. Rozszerzenie **PostGIS** dodaje typy geograficzne, funkcje odległości i indeks, który pomija odległe punkty.

Obraz `postgres:17` nie zawiera PostGIS. Masz dwie drogi. Możesz użyć obrazu `docker.io/postgis/postgis:17-3.5`, który jest publikowany tylko dla architektury `amd64`, więc na Apple Silicon działa w emulacji i wolniej. Możesz też doinstalować pakiet w kontenerze z części 1:

```console
$ podman exec pg-sip apt-get update
$ podman exec pg-sip apt-get install -y postgresql-17-postgis-3
```

Instalacja zniknie po usunięciu i ponownym utworzeniu kontenera (dane w wolumenie zostaną, ale zapytania na typach geograficznych przestaną działać do czasu ponownej instalacji). Funkcje PostGIS mają przedrostek `ST_` (od *spatial type*, typ przestrzenny).

Bez takich narzędzi łatwo o kod, który działa dla dziesięciu przystanków i dławi się przy dziesięciu tysiącach, bo liczy odległość do każdego z nich. Zobaczysz, jak wybrać typ kolumny, zapisać punkt, trasę i strefę oraz pytać o sąsiedztwo tak, żeby baza skorzystała z indeksu.

## 1. Jak to działa: `geography` vs `geometry`, `SRID 4326` i kolejność `(lon, lat)`!

Współrzędne z odbiorników GPS i map internetowych przychodzą w układzie odniesienia **WGS 84 (`SRID 4326`)** jako długość (`longitude`, wschód–zachód, w Polsce ok. `14°..24°`) i szerokość geograficzna (`latitude`, północ–południe, w Polsce ok. `49°..54°`).

**SRID** to numer układu współrzędnych, czyli umowa mówiąca, co oznaczają zapisane liczby. `4326` to ten sam układ, którego używa GPS. Ziemia nie jest płaska, więc odległości między dwoma punktami zapisanymi w stopniach nie policzysz zwykłym twierdzeniem Pitagorasa.

W PostGIS masz do wyboru dwa główne typy kolumn:

- **`geography(..., 4326)` — dobry domyślny wybór dla aplikacji miejskich i krajowych.** Funkcje odległości i promienia (`ST_Distance`, `ST_DWithin`, `ST_Length`) liczą po elipsoidzie Ziemi i używają **metrów**. Obliczenia są kosztowniejsze niż na płaszczyźnie, a część funkcji PostGIS nie obsługuje tego typu.
- **`geometry(..., 4326)` lub lokalny układ metryczny (np. `SRID 2180` dla Polski):** operuje na płaszczyźnie kartezjańskiej (w `4326` jednostką byłby *stopień kątowy*, gdzie 1° szerokości i 1° długości na szerokości Warszawy to odpowiednio ok. 111 km i 68 km). Po `geometry` sięgasz, gdy potrzebujesz funkcji niedostępnych dla `geography` albo gdy obszar jest niewielki i liczy się szybkość obliczeń.

> **Pułapka (`ST_MakePoint(lon, lat)` = `(X, Y)`, odwrotnie niż w zapisie map internetowych):** oś pozioma `X` to **długość geograficzna (`longitude`, np. `21.0030` dla Warszawy)**, a oś pionowa `Y` to **szerokość geograficzna (`latitude`, np. `52.2288`)**. Dlatego piszesz **`ST_SetSRID(ST_MakePoint(lon, lat), 4326)`**. Jeśli podasz `(52.2288, 21.0030)`, autobus z Warszawy znajdzie się na Półwyspie Arabskim, a baza nie zgłosi błędu, bo to też poprawne współrzędne.

## 2. Trzy kształty SIP + indeks `GiST`

Dodajemy do modelu lokalizację przystanków, linię przebiegu wariantu po ulicach oraz wielokąt strefy taryfowej:

```sql
CREATE EXTENSION IF NOT EXISTS postgis;

-- 1. Punkt (Point): dokładna pozycja GPS słupka przystankowego
ALTER TABLE sip.przystanki
    ADD COLUMN lokalizacja geography(Point, 4326);

CREATE INDEX idx_przystanki_lokalizacja_gist
    ON sip.przystanki USING gist (lokalizacja);

-- 2. Łamana (LineString): dokładny ślad wariantu trasy po jezdniach
ALTER TABLE sip.warianty_trasy
    ADD COLUMN przebieg geography(LineString, 4326);

CREATE INDEX idx_warianty_przebieg_gist
    ON sip.warianty_trasy USING gist (przebieg);

-- 3. Wielokąt (Polygon): granica Strefy 1
CREATE TABLE sip.strefy_taryfowe (
    numer   smallint PRIMARY KEY,
    obszar  geography(Polygon, 4326) NOT NULL
);
CREATE INDEX idx_strefy_obszar_gist ON sip.strefy_taryfowe USING gist (obszar);
```

**Indeks `GiST`** dla danych przestrzennych grupuje obiekty leżące blisko siebie i pamięta dla każdej grupy opisujący ją prostokąt. Szukając w okolicy punktu, baza odrzuca całe grupy, których prostokąt jest za daleko, zamiast sprawdzać każdy przystanek. Zapis `::geography` to rzutowanie punktu na typ geograficzny.

Następne zapytania zapisują współrzędne trzech przystanków i szukają tych w promieniu **600 metrów** od pasażera stojącego przy Pałacu Kultury (`lon = 21.0060, lat = 52.2318`):

```sql
UPDATE sip.przystanki
SET lokalizacja = ST_SetSRID(ST_MakePoint(21.0030, 52.2288), 4326)::geography
WHERE kod = 'CENTR-00';

UPDATE sip.przystanki
SET lokalizacja = ST_SetSRID(ST_MakePoint(20.9982, 52.2331), 4326)::geography
WHERE kod = 'RONDO-01';

UPDATE sip.przystanki
SET lokalizacja = ST_SetSRID(ST_MakePoint(20.9679, 52.1672), 4326)::geography
WHERE kod = 'LOTN-01';

-- 5 najbliższych przystanków w promieniu 600 m (używa indeksu GiST!):
SELECT
    kod,
    nazwa,
    round(ST_Distance(
        lokalizacja,
        ST_SetSRID(ST_MakePoint(21.0060, 52.2318), 4326)::geography
    )) AS dystans_m
FROM sip.przystanki
WHERE ST_DWithin(
    lokalizacja,
    ST_SetSRID(ST_MakePoint(21.0060, 52.2318), 4326)::geography,
    600
)
ORDER BY dystans_m
LIMIT 5;
```

Trzy polecenia `UPDATE` wpisują współrzędne, a zapytanie zwraca dwa wiersze: `CENTR-00` w odległości 392 m i `RONDO-01` w odległości 552 m. Lotnisko leży kilka kilometrów dalej, więc nie przechodzi przez `ST_DWithin`. Punkt pasażera występuje w zapytaniu dwa razy: w `SELECT` służy do policzenia odległości, którą pokażesz, a w `WHERE` do odrzucenia dalekich przystanków. W aplikacji obie współrzędne przekazuje się jako parametry zapytania.

> **Pułapka (`ST_Distance(...) < 600` NIE używa indeksu `GiST`):** warunek `WHERE ST_Distance(lokalizacja, $pkt) < 600` każe bazie policzyć odległość dla **każdego przystanku w tabeli** (`Seq Scan`). Filtruj predykatem **`ST_DWithin(lokalizacja, $pkt, 600)`**, który najpierw wybiera z indeksu **`GiST`** kandydatów według prostokątów otaczających (*bounding boxes*), a dokładną odległość liczy tylko dla nich. `ST_Distance` zostaje na liście `SELECT`, gdzie działa na przefiltrowanych wierszach.

## 3. Wykrywanie zjazdu z trasy i sprawdzanie strefy

Te same narzędzia odpowiadają na dwa kolejne pytania. Pierwsze to odległość punktu od łamanej: `ST_DWithin` działa dla dowolnych kształtów, więc „czy autobus jest najwyżej 80 m od przebiegu trasy” zapisuje się tak samo jak szukanie przystanków w promieniu. Drugie to przynależność punktu do obszaru:

- **Czy pojazd zjechał z trasy wariantu o więcej niż 80 metrów?**
  `SELECT NOT ST_DWithin(w.przebieg, $pozycja_gps, 80) AS poza_trasa FROM sip.warianty_trasy w WHERE w.id = $1;`
- **W której strefie biletowej leży nowy przystanek?**
  `SELECT s.numer FROM sip.strefy_taryfowe s JOIN sip.przystanki p ON ST_Covers(s.obszar, p.lokalizacja) WHERE p.id = $1;`

Pojedynczy odczyt GPS potrafi odbiec o kilkadziesiąt metrów, szczególnie między wysokimi budynkami, dlatego alarm o zjechaniu z trasy lepiej podnosić po kilku kolejnych pozycjach poza korytarzem. `ST_Covers` uwzględnia punkty na granicy wielokąta, więc przystanek leżący na granicy dwóch stref może należeć do obu; potrzebna jest reguła, która wybiera jedną.

## Ćwiczenia

1. **Walidacja współrzędnych dla Polski:** jak za pomocą ograniczenia `CHECK` upewnić się przy zapisie, że dyspozytor nie zamienił miejscami `lat` i `lon` przy dodawaniu przystanku na terenie Polski?
2. **KNN (`<->`) — najbliższe bez sztywnego promienia:** na przedmieściach w promieniu 600 m może nie być żadnego przystanku, a aplikacja mimo to chce pokazać **3 najbliższe przystanki** (choćby były 2,4 km dalej), wykorzystując indeks `GiST`. Jakiego operatora w `ORDER BY` użyjesz?

<details><summary>Rozwiązania referencyjne</summary>

1. Możesz sprawdzić zakresy współrzędnych geograficznych Polski (`lon` ok. `14..24.5`, `lat` ok. `49..55`) na rzutowaniu do geometrii:
   ```sql
   CHECK (
       lokalizacja IS NULL OR (
           ST_X(lokalizacja::geometry) BETWEEN 14.0 AND 24.5 AND
           ST_Y(lokalizacja::geometry) BETWEEN 49.0 AND 55.0
       )
   )
   ```
   Gdy ktoś poda `(52.23, 21.00)`, `ST_X` wyniesie `52.23` i baza odrzuci odwrócone współrzędne.
2. PostGIS udostępnia operator odległościowy KNN **`<->`**, dzięki któremu indeks `GiST` zwraca wiersze w kolejności rosnącej odległości od punktu:
   ```sql
   SELECT kod, nazwa,
          round(ST_Distance(lokalizacja, $1::geography)) AS dystans_m
   FROM sip.przystanki
   WHERE lokalizacja IS NOT NULL
   ORDER BY lokalizacja <-> $1::geography
   LIMIT 3;
   ```

</details>

## Ściągawka

| Potrzeba w SIP | Rozwiązanie w PostGIS |
|---|---|
| Odległości GPS od razu w **metrach** | Typ kolumny `geography(Point/LineString/Polygon, 4326)` |
| Kolejność współrzędnych w konstruktorze | **`ST_MakePoint(lon, lat)`** — najpierw długość (`~21.0`), potem szerokość (`~52.2`) |
| Indeks przestrzenny | `CREATE INDEX ... USING gist (lokalizacja)` |
| Szukanie punktów/tras w promieniu $R$ metrów | `WHERE ST_DWithin(kolumna, $punkt, R)` (korzysta z `GiST`) |
| $K$ najbliższych obiektów niezależnie od promienia | `ORDER BY kolumna <-> $punkt LIMIT K` (KNN na `GiST`) |

## Podsumowanie

1. W aplikacjach mapowych i transportowych zacznij od typu `geography(..., 4326)` z indeksem `GiST`: odległości są od razu w metrach.
2. Pilnuj kolejności **`(lon, lat)`** w `ST_MakePoint` i filtruj odległość funkcją **`ST_DWithin`**, a nie `ST_Distance(...) < R`.
3. Schemat SIP jest kompletny. Kolejna część tutorialu korzysta z niego przy zaawansowanym SQL i optymalizacji zapytań.

<!-- nawigacja -->

---

**Poprzedni moduł:** [10. Modelowanie tras, wariantów, kursów i przesiadek](10-trasy-warianty-kursy-sip.md) · **Następna część:** [3. Zaawansowany SQL, indeksy i wydajność](../03-zaawansowany-sql/01-cte-rekurencja.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
