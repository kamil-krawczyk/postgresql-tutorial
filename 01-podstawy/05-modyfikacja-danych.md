---
id: "5"
title: "Modyfikacja danych i bezpieczne operacje"
difficulty: "intermediate"
section: "01-podstawy"
---

# 5. Modyfikacja danych i bezpieczne operacje

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** [4. SQL do sprawnego codziennego pisania: `JOIN`, `GROUP BY` i `NULL`](04-sql-codzienny.md)
- **Cele nauki:**
  1. Wykonywać idempotentne **upserty** (`INSERT ... ON CONFLICT DO UPDATE`).
  2. Unikać zbędnych zapisów dzięki `WHERE ... IS DISTINCT FROM EXCLUDED...`.
  3. Korzystać z **`RETURNING`** oraz wybierać między *hard* i *soft delete*.

---

Aplikacja rzadko ma ten komfort, że każde dane trafiają do bazy dokładnie raz. Import rozkładów uruchamia się codziennie, żądanie sieciowe bywa ponawiane po błędzie, a zadanie z kolejki potrafi wykonać się dwukrotnie. Operacja, którą można bezpiecznie powtórzyć i która za drugim razem niczego już nie zmieni, nazywa się **idempotentna**. Ten moduł pokazuje, jak taką operację zapisać w SQL, jak od razu dowiedzieć się, co się zmieniło, i co właściwie powinno znaczyć „usunąć”.

Pierwszy odruch to najpierw `SELECT`, a potem `INSERT` albo `UPDATE` zależnie od wyniku. Działa to, dopóki nikt inny nie zapisuje w tym samym czasie. Drugi uruchomiony import potrafi wstawić wiersz między tymi dwoma krokami i jeden z procesów kończy się błędem duplikatu. Usuwanie ma własne kłopoty: skasowanego wiersza nie odzyskasz żadnym zapytaniem, a oznaczanie wierszy jako usunięte zmienia wymagania wobec każdego kolejnego zapytania. Zobaczysz więc upsert na przykładzie importu przystanków, odczytywanie wyniku zmiany bez drugiego zapytania oraz oba sposoby usuwania razem z ich ceną.

## 1. Idempotentny import przystanków (`ON CONFLICT` + `RETURNING`)

Codzienny import przystanków z pliku GTFS zawiera trzy rodzaje wierszy: część już istnieje bez zmian (`CENTR-01`), część zmieniła nazwę (`RONDO-01`), a część jest nowa (`BEMOW-01`). Pętla z `SELECT`, `IF` i `INSERT`/`UPDATE` wymaga wielu zapytań, a dwa równoległe importy mogą w niej wstawić ten sam kod. **Upsert** (z *update* i *insert*) robi to jednym, **atomowym** poleceniem, czyli takim, które wykonuje się w całości albo wcale i w którego środek nikt inny nie może się wciąć.

Czytaj poniższe zapytanie od góry. `INSERT` próbuje wstawić trzy wiersze. `ON CONFLICT (kod)` mówi, co zrobić, gdy wiersz o takim `kod` już istnieje; wskazana kolumna musi mieć więz `UNIQUE` lub `PRIMARY KEY`. `DO UPDATE SET` aktualizuje wtedy istniejący wiersz, a `EXCLUDED` to nazwa wiersza, którego nie udało się wstawić, więc `EXCLUDED.nazwa` to nowa nazwa z pliku. Dodatkowy warunek `WHERE` ogranicza aktualizację do wierszy, w których coś się faktycznie zmieniło. `IS DISTINCT FROM` porównuje jak `<>`, ale traktuje `NULL` jak zwykłą wartość. Na końcu `RETURNING` zwraca wiersze wstawione lub zmienione, tak jak zrobiłby to `SELECT`:

```sql
INSERT INTO sip.przystanki (kod, nazwa, dzielnica, na_zadanie)
VALUES
    ('CENTR-01', 'Dworzec Centralny', 'Śródmieście', false),   -- bez zmian!
    ('RONDO-01', 'Rondo ONZ (nowa)',  'Wola',        false),   -- aktualizacja!
    ('BEMOW-01', 'Ratusz Bemowo',     'Bemowo',      false)    -- nowy!
ON CONFLICT (kod) DO UPDATE
SET nazwa = EXCLUDED.nazwa
WHERE sip.przystanki.nazwa IS DISTINCT FROM EXCLUDED.nazwa
RETURNING id, kod, nazwa;
```

Wynik z PostgreSQL 17 (na bazie z `sql/00-seed-sip.sql`):

```text
 id |   kod    |      nazwa
----+----------+------------------
  2 | RONDO-01 | Rondo ONZ (nowa)
  9 | BEMOW-01 | Ratusz Bemowo
(2 rows)

INSERT 0 2
```

Dwa szczegóły tego wyniku:
1. **`CENTR-01` nie został zmieniony ani zwrócony**, bo klauzula `WHERE ... IS DISTINCT FROM EXCLUDED.nazwa` odfiltrowała identyczną nazwę. Każdy `UPDATE` w PostgreSQL zapisuje nową wersję wiersza, a starą sprząta później `VACUUM`, więc pominięcie niezmienionych wierszy oszczędza obie prace. `RETURNING` nie zwróci jednak `id` pominiętych wierszy; jeśli ich potrzebujesz, pobierz je osobnym zapytaniem.
2. **`BEMOW-01` dostał `id = 9`**, mimo że wcześniej było tylko 6 przystanków — ponieważ w PostgreSQL wartość z sekwencji `IDENTITY` jest pobierana *przed* sprawdzeniem konfliktu `UNIQUE` (`CENTR-01` i `RONDO-01` zużyły 7 i 8). Dlatego **luki w `id` są normalne** i nie można zakładać, że `id` to kolejne liczby.

> **Pułapka:** w tym warunku `!=` nie zastąpi `IS DISTINCT FROM`. Porównanie `!=` z `NULL` daje `NULL`, więc zmiana z `NULL` na wartość (lub odwrotnie) zostałaby pominięta.

W imporcie trzeba uwzględnić jeszcze dwie rzeczy. Jeśli ten sam `kod` wystąpi w jednym `INSERT` dwa razy, całe polecenie kończy się błędem `ON CONFLICT DO UPDATE command cannot affect row a second time`, więc duplikaty usuń wcześniej. Upsert nie zauważy też przystanków, które zniknęły z pliku: ich wycofanie wymaga osobnego kroku.

### `RETURNING` przy `UPDATE` i `DELETE`

`RETURNING` działa też bez upsertu. Po `INSERT` daje nadane `id` bez drugiego zapytania (i bez ryzyka, że odczytasz wiersz wstawiony w międzyczasie przez kogoś innego), po `UPDATE` nowe wartości, a po `DELETE` zawartość usuniętych wierszy:

```sql
UPDATE sip.przystanki
SET na_zadanie = true
WHERE kod = 'BEMOW-01'
RETURNING id, kod, na_zadanie;
```

Jeśli żaden wiersz nie pasuje do warunku, dostaniesz pusty wynik. Aplikacja może na tej podstawie odpowiedzieć „nie znaleziono” zamiast udawać, że zapis się udał.

## 2. Hard delete vs Soft delete

Użytkownik klika „usuń przystanek”. Czy wiersz ma naprawdę zniknąć? Jeśli kiedyś trzeba będzie odtworzyć, skąd odjeżdżały kursy sprzed roku, samo `DELETE` tę informację zniszczy (albo, przy kluczu obcym, w ogóle się nie wykona). Są dwie drogi:

- **Hard delete (`DELETE`):** wiersz znika z tabeli, więc zapytania i `UNIQUE` nie wymagają dodatkowych warunków, a tabela i indeksy są mniejsze. Jeśli historia jest potrzebna, przenieś dane do tabeli archiwalnej albo oznacz rekord okresem obowiązywania (`daterange`).
- **Soft delete (`deleted_at timestamptz`):** wiersz zostaje z datą usunięcia, więc łatwo go przywrócić. W zamian **każde** zapytanie musi zawierać `WHERE deleted_at IS NULL`, klucze obce nadal pozwalają wskazać „usunięty” wiersz, a zwykłe `UNIQUE (kod)` nie pozwala dodać rekordu ponownie (potrzebny jest indeks częściowy `CREATE UNIQUE INDEX ... ON tabela (kod) WHERE deleted_at IS NULL`). Stosuj go tam, gdzie przywracanie jest rzeczywistym wymaganiem.

**Indeks częściowy**, o którym mowa w drugim punkcie, to indeks obejmujący tylko wiersze spełniające warunek. Unikalność jest wtedy pilnowana wyłącznie wśród nieusuniętych rekordów, więc usunięty `ZAEJ-01` nie blokuje dodania nowego. Bez niego taki zapis kończy się błędem `duplicate key value violates unique constraint "przystanki_kod_key"`. Zwróć uwagę, że trzeba wtedy usunąć zwykły więz `UNIQUE`, bo to on blokuje powtórkę. Upsert dla takiej tabeli musi też powtórzyć warunek indeksu: `ON CONFLICT (kod) WHERE deleted_at IS NULL`.

## Ćwiczenia

1. Uruchom powyższy `INSERT ... ON CONFLICT` drugi raz bez żadnych zmian w danych. Ile wierszy zwróci `RETURNING`?
2. Dopisz do `DO UPDATE` także aktualizację kolumny `dzielnica`, gdy zmieni się nazwa **albo** dzielnica (`na_zadanie` nadal zostaje bez zmian).

<details><summary>Odpowiedź</summary>

1. **0 wierszy** (`INSERT 0 0`), ponieważ zarówno `CENTR-01`, `RONDO-01`, jak i `BEMOW-01` mają już identyczne nazwy w bazie.
2.
   ```sql
   ON CONFLICT (kod) DO UPDATE
   SET nazwa = EXCLUDED.nazwa,
       dzielnica = EXCLUDED.dzielnica
   WHERE (sip.przystanki.nazwa, sip.przystanki.dzielnica)
         IS DISTINCT FROM (EXCLUDED.nazwa, EXCLUDED.dzielnica)
   RETURNING id, kod, nazwa, dzielnica;
   ```

</details>

## Ściągawka

| Konstrukcja | Zastosowanie |
|---|---|
| `ON CONFLICT (kod) DO NOTHING` | Wstaw nowe rekordy, istniejące pomiń |
| `ON CONFLICT (kod) DO UPDATE` | Atomowy *upsert* (`EXCLUDED` = nowy wiersz) |
| `WHERE ... IS DISTINCT FROM ...` | Pomija przepisywanie niezmienionych wierszy |
| `RETURNING id, ...` | Zwraca zmienione/dodane wiersze bez drugiego `SELECT` |
| Luki w `id` | Normalne w PostgreSQL przy konfliktach i `ROLLBACK` |

## Podsumowanie

1. Upsert z `ON CONFLICT ... WHERE ... IS DISTINCT FROM ... RETURNING` pozwala powtarzać import bez duplikatów i bez zbędnych zapisów.
2. Numeracja `id` (`IDENTITY` / `serial`) nie jest ciągła: luki powstają przy konfliktach i wycofanych transakcjach.

<!-- nawigacja -->

---

**Poprzedni moduł:** [4. SQL do sprawnego codziennego pisania: `JOIN`, `GROUP BY` i `NULL`](04-sql-codzienny.md) · **Następna część:** [2. Projektowanie schematów i domena SIP](../02-modelowanie/01-wymagania-do-erd.md) · [Spis treści](../README.md#część-1-fundamenty-i-sql)
