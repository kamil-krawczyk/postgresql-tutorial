---
id: "2"
title: "Normalizacja (1NF–3NF/BCNF) — dlaczego dzielimy tabele"
difficulty: "intermediate"
section: "02-modelowanie"
prerequisites:
  - "02-modelowanie/01-wymagania-do-erd.md"
---

# 2. Normalizacja (1NF–3NF/BCNF) — *dlaczego* dzielimy tabele

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [1. Od wymagań biznesowych do modelu ERD](01-wymagania-do-erd.md)
- **Cele nauki:**
  1. Zrozumieć normalizację jako sposób na to, by **każdy fakt był zapisany w bazie w jednym miejscu**.
  2. Rozpoznawać anomalie wstawiania, aktualizacji i usuwania w jednej płaskiej tabeli.
  3. Przeprowadzić krok po kroku transformację surowej tabeli rozkładowej przez **1NF → 2NF → 3NF / BCNF**.

---

Po co rozbijać dane na pięć tabel i pisać `JOIN`, skoro można trzymać wszystko w jednej? W płaskiej tabeli ten sam fakt jest zapisany w wielu wierszach. Gdy zmieni się tylko część z nich, powstają **sprzeczne kopie**, a z samych danych nie da się już ustalić, która jest właściwa.

**Normalizacja** to zestaw reguł, które pozwalają takie powtórzenia wykryć i usunąć. Reguły nazywają się **postaciami normalnymi** i nakłada się je po kolei: tabela w trzeciej postaci spełnia też pierwszą i drugą. Wszystkie opierają się na jednym pytaniu: **od czego zależy wartość w tej kolumnie?** Jeśli znając `id` przystanku, zawsze znasz jego nazwę, mówimy, że nazwa **zależy funkcyjnie** od `id` (zapisuje się to `id → nazwa`). **Klucz** to zestaw kolumn, od którego zależy cały wiersz.

Typowy przypadek: przystanek zmienia nazwę, ktoś poprawia ją w jednym miejscu i od tej chwili aplikacja pokazuje dwie nazwy, zależnie od tego, z którego wiersza czyta. Nikt nie popełnił błędu w zapytaniu, bo błąd tkwi w układzie tabel. Zaczniesz od jednej płaskiej tabeli rozkładowej i zobaczysz trzy operacje, które ją psują albo których nie da się na niej wykonać. Potem rozłożysz ją w trzech krokach, sprawdzisz wynik na bazie i przekonasz się, że widok „wszystko obok siebie” nadal da się otrzymać jednym zapytaniem.

## 1. Punkt wyjścia: „tabela jak z Excela” i trzy anomalie

Załóżmy, że ktoś zaprojektował jedną tabelę `rozklad_plaski`:

| `wariant_id` | `kolejnosc` | `przystanek_kod` | `przystanek_nazwa` | `gmina_kod` | `gmina_taryfa` | `linie_przesiadkowe` |
|---|---|---|---|---|---|---|
| 1 | 1 | `CENTR-01` | Dworzec Centralny | `WAW` | Strefa 1 | `"9, 24, 504"` |
| 1 | 2 | `OCHOT-01` | Plac Narutowicza | `WAW` | Strefa 1 | `"9, 15"` |
| 1 | 3 | `PRUSZ-01` | PKP Pruszków | `PRU` | Strefa 2 | `""` |
| 3 | 1 | `CENTR-01` | Dw. Centralny | `WAW` | Strefa 1 | `"175, 504"` |

Już cztery wiersze pokazują trzy rodzaje problemów, nazywanych anomaliami. **Anomalia** to sytuacja, w której zwykła, poprawnie zapisana operacja psuje dane albo nie da się jej wykonać.

1. **Anomalia aktualizacji (*Update Anomaly*):** w wierszach 1 i 4 ten sam przystanek `CENTR-01` nazywa się raz `Dworzec Centralny`, a raz `Dw. Centralny`. A jeśli gmina `PRU` przejdzie ze `Strefy 2` do `Strefy 1`, musisz zaktualizować tysiące wierszy trasy; przeoczenie jednego daje różne ceny biletów na tym samym przystanku.
2. **Anomalia wstawiania (*Insert Anomaly*):** podpisujesz umowę z nową gminą `PIAS` (`Strefa 2`), ale nie wyznaczono jeszcze żadnego wariantu trasy — nie masz gdzie zapisać gminy w bazie, bo `wariant_id` jest częścią klucza głównego.
3. **Anomalia usuwania (*Delete Anomaly*):** zawieszasz na wakacje jedyną linię jeżdżącą do gminy `PRU` (`DELETE FROM rozklad_plaski WHERE wariant_id = 1`) — i przy okazji tracisz informację o istnieniu przystanku `PKP Pruszków` oraz taryfy gminy `PRU`.

## 2. Transformacja krok po kroku: 1NF → 2NF → 3NF (i BCNF)

Naprawimy ten schemat trzema regułami, każda usuwa inny rodzaj powtórzeń.

### Krok 1: Pierwsza postać normalna (1NF) — atomowe wartości, zero list w komórce

**Zasada 1NF:** każda kolumna w wierszu przechowuje pojedynczą, niepodzielną wartość danego typu (żadnych grup powtarzających się kolumn `linia_1, linia_2, linia_3` ani napisów po przecinku `"9, 24, 504"`).

Słowo „atomowa” nie znaczy, że wartości nie da się podzielić w ogóle (datę też można rozłożyć na dzień i miesiąc), tylko że baza i aplikacja traktują ją jako jedną całość. Lista linii taka nie jest, bo pytamy o pojedyncze jej elementy. Na `"9, 24, 504"` nie założysz `FOREIGN KEY` do tabeli `linie`, zapytanie `LIKE '%9%'` znajdzie też linię `190`, a wyznaczenie przesiadek zmusza do parsowania tekstu. W naszym docelowym modelu przesiadki wynikają z tego, które warianty spotykają się na tym samym `przystanek_id` — kolumna `linie_przesiadkowe` powtarzała informację, którą da się wyliczyć.

### Krok 2: Druga postać normalna (2NF) — zależność od *całego* klucza złożonego

W naszej płaskiej tabeli kluczem głównym jest para **`(wariant_id, kolejnosc)`**.
**Zasada 2NF:** w tabeli z kluczem złożonym każda kolumna niekluczowa musi zależeć od **całej** pary `(wariant_id, kolejnosc)`, a nie tylko od jej części.

- `czas_min` zależy od całego `(wariant_id, kolejnosc)` — zostaje w `wariant_przystanki`.
- Natomiast `przystanek_nazwa`, `gmina_kod` i `gmina_taryfa` opisują sam **przystanek**: są takie same w każdym wariancie, który przez niego przejeżdża. Wydzielamy więc tabelę `przystanki`. (Ściśle biorąc, w tej tabeli klucz wyznacza przystanek, a dopiero przystanek nazwę, więc to zależność przechodnia, o której mówi krok 3. Czystym naruszeniem 2NF byłaby kolumna `kierunek`, zależna od samego `wariant_id`).

```sql
-- Po 2NF: wariant_przystanki trzyma wyłącznie fakty o pozycji na wariancie!
-- (wariant_id, kolejnosc) -> przystanek_id, czas_min
```

### Krok 3: Trzecia postać normalna (3NF / BCNF) — brak zależności przechodnich

Po drugim kroku każda kolumna zależy od całego klucza, ale może zależeć od niego okrężnie, przez inną kolumnę. Przyjrzyjmy się wydzielonej przed chwilą tabeli `przystanki(id PK, kod, nazwa, gmina_kod, gmina_taryfa)`:

- `nazwa` zależy bezpośrednio od klucza przystanku `id`,
- `gmina_kod` zależy od przystanku `id` (w której gminie stoi słupek),
- **ale `gmina_taryfa` zależy od `gmina_kod`, a nie od samego przystanku.** To tzw. *zależność przechodnia* (`przystanek → gmina → taryfa`).

**Zasada 3NF:** kolumna niekluczowa zależy od klucza, całego klucza i od niczego poza kluczem. **BCNF** jest ostrzejsza: wymaga tego od wszystkich kolumn, także tych należących do klucza. Różnica pojawia się dopiero w tabelach z kilkoma nakładającymi się kluczami, a w typowym schemacie obie postacie się pokrywają. Wydzielamy tabelę `gminy`:

```sql
CREATE TABLE sip.gminy (
    kod     text PRIMARY KEY,
    nazwa   text NOT NULL,
    strefa  smallint NOT NULL CHECK (strefa IN (1, 2))
);

-- W tabeli przystanki zostaje wyłącznie klucz obcy gmina_kod REFERENCES sip.gminy(kod)!
```

Ten podział ma swoją cenę: żeby pokazać przystanek razem ze strefą, trzeba złączyć dwie tabele (`przystanki JOIN gminy ON gminy.kod = przystanki.gmina_kod`). W zamian trzy anomalie zniknęły:

- zmiana taryfy Pruszkowa to **`UPDATE` dokładnie 1 wiersza** w `sip.gminy`,
- nową gminę dodajesz bez żadnego przystanku i bez żadnej trasy,
- usunięcie wariantu trasy nie kasuje ani przystanku, ani gminy.

Możesz to sprawdzić na schemacie z tej części. Po utworzeniu `sip.gminy` (blok wyżej) dodaj dwie gminy, podłącz do nich przystanki i zmień strefę:

```sql
INSERT INTO sip.gminy (kod, nazwa, strefa) VALUES ('WAW', 'Warszawa', 1), ('PRU', 'Pruszków', 2);
ALTER TABLE sip.przystanki ADD COLUMN gmina_kod text REFERENCES sip.gminy(kod);
UPDATE sip.przystanki SET gmina_kod = 'WAW';

UPDATE sip.gminy SET strefa = 1 WHERE kod = 'PRU';   -- jeden wiersz, niezależnie od liczby przystanków
```

Widok „jak z Excela” nie znika. Odtwarzasz go złączeniem wtedy, gdy jest potrzebny, a każda wartość pochodzi z jednego miejsca:

```sql
SELECT wp.wariant_id, wp.kolejnosc, p.kod, p.nazwa, g.kod AS gmina, g.strefa
FROM sip.wariant_przystanki AS wp
JOIN sip.przystanki AS p ON p.id = wp.przystanek_id
JOIN sip.gminy AS g ON g.kod = p.gmina_kod
WHERE wp.wariant_id = 1
ORDER BY wp.kolejnosc;
```

```text
 wariant_id | kolejnosc |   kod    |       nazwa       | gmina | strefa
------------+-----------+----------+-------------------+-------+--------
          1 |         1 | CENTR-00 | Dworzec Centralny | WAW   |      1
          1 |         2 | OCHOT-01 | Plac Narutowicza  | WAW   |      1
          1 |         3 | LOTN-01  | Lotnisko Chopina  | WAW   |      1
(3 rows)
```

## Ćwiczenia

1. **Diagnoza naruszenia postaci normalnej:** w tabeli `kursy(id PK, wariant_id FK, pojazd_id FK, marka_pojazdu text, liczba_miejsc smallint)` wskaż, która postać normalna została złamana i jaką anomalię wywoła wymiana autobusu w zajezdni.
2. **BCNF w jednym zdaniu:** w tabeli `dyzury_dyspozytorow(data, zmiana, pokoj, dyspozytor_id)` założono klucz główny `(data, zmiana, pokoj)`, ale w regulaminie każdy dyspozytor na danej zmianie siedzi zawsze tylko w jednym pokoju (`(data, zmiana, dyspozytor_id) → pokoj`). Jak upewnić się w PostgreSQL, że żaden wpis nie złamie tego niezmiennika?

<details><summary>Rozwiązania referencyjne</summary>

1. Naruszono **3NF**: `marka_pojazdu` oraz `liczba_miejsc` zależą od `pojazd_id`, a od klucza głównego `kursy.id` tylko przechodnio. Jeśli w tabeli `pojazdy` poprawisz błędnie wpisaną liczbę miejsc z 90 na 105, historyczne i przyszłe wiersze w `kursy` zostaną ze sprzeczną wartością. Te dwie kolumny powinny być tylko w tabeli `pojazdy`, chyba że mają być celową kopią stanu z dnia kursu (moduł 3).
2. Dodajesz jawny więz unikalności `UNIQUE (data, zmiana, dyspozytor_id)` obok `PRIMARY KEY (data, zmiana, pokoj)` — dzięki czemu sama baza danych egzekwuje oba klucze kandydujące.

</details>

## Ściągawka

| Postać normalna | Proste pytanie kontrolne | Jak naprawić naruszenie? |
|---|---|---|
| **1NF** | Czy w którejś kolumnie trzymam listę po przecinku lub kolumny `x1, x2, x3`? | Rozbij na wiersze w osobnej tabeli podrzędnej / łączącej |
| **2NF** | Czy przy kluczu złożonym `(A, B)` jakaś kolumna zależy tylko od samego `A`? | Przenieś tę kolumnę do tabeli z kluczem `A` |
| **3NF / BCNF** | Czy kolumna `Z` opisuje inną niekluczową kolumnę `Y` zamiast klucza głównego `id`? | Wydziel słownik / encję `Y` do osobnej tabeli z `FOREIGN KEY` |

## Podsumowanie

1. **3NF to dobry punkt wyjścia dla schematu OLTP** (wiele krótkich odczytów i zapisów): każdy fakt zapisujesz raz, więc zmiana dotyczy jednego wiersza i nie zostawia sprzecznych kopii.
2. `JOIN` kilkudziesięciu wierszy z małym słownikiem po zaindeksowanym kluczu jest tani. Kosztowne bywają złączenia milionów wierszy, ale to sprawdza się w planie zapytania, a nie zakłada z góry.
3. Dopiero gdy masz poprawny model w 3NF, rozważ wyjątki opisane w kolejnym module.

<!-- nawigacja -->

---

**Poprzedni moduł:** [1. Od wymagań biznesowych do modelu ERD](01-wymagania-do-erd.md) · **Następny moduł:** [3. Świadoma denormalizacja i kiedy łamać 3NF](03-denormalizacja.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
