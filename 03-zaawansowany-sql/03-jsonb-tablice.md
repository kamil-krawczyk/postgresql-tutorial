---
id: "3"
title: "Praca z JSONB, tablicami i payloadami API"
difficulty: "advanced"
section: "03-zaawansowany-sql"
prerequisites:
  - "03-zaawansowany-sql/02-window-functions.md"
---

# 3. Praca z `JSONB`, tablicami i payloadami API

## Informacje o module

- **Poziom trudności:** advanced
- **Wymagania wstępne:** [2. Funkcje oknowe (Window Functions)](02-window-functions.md)
- **Cele nauki:**
  1. Rozróżniać operatory `JSONB` (`->` vs `->>` vs **`@>`**) i wiedzieć, dlaczego `parametry->>'kolor' = '...'` **nie** użyje indeksu `GIN`, a `parametry @> '{"kolor": "..."}'` już tak.
  2. Aktualizować pojedyncze pole dokumentu przez `jsonb_set` oraz operator konkatenacji `||`.
  3. Składać zagnieżdżone odpowiedzi z relacyjnych tabel jednym zapytaniem (`jsonb_build_object` + `jsonb_agg` z `ORDER BY`) bez problemu N+1.

---

W części 2 (moduł 6) ustaliliśmy, że w `sip.tablice` wspólne pola (`id`, `przystanek_id`, `kod`) trzymamy w zwykłych kolumnach, a cechy zależne od modelu (`typ_matrycy`, `kolor`, `wiersze`, `jasnosc_nit`, `tts`) w kolumnie **`JSONB`**. Ten moduł pokazuje, jak pisać warunki, które korzystają z indeksu **`GIN`**, jak zmieniać fragment dokumentu i jak składać JSON z tabel.

Dokument w kolumnie łatwo zapisać, trudniej dobrze z niego korzystać. Dwa warunki, które wyglądają na równoważne, różnią się tym, czy baza użyje indeksu, a poprawka jednego pola przez pobranie całego dokumentu do aplikacji może skasować cudzą zmianę. Obie rzeczy wychodzą na jaw dopiero przy większej tabeli i większym ruchu.

Zanim przejdziemy do indeksów, dwa operatory dostępu, które spotkasz wszędzie. `->` wyjmuje fragment dokumentu i zwraca `jsonb`, więc można sięgać dalej (`parametry->'a'->'b'`). `->>` wyjmuje wartość jako `text`, gotową do wyświetlenia lub rzutowania. Dla tablicy `TAB-CENTR-01` wyrażenie `parametry->'kolor'` da `"bursztynowy"` (napis JSON, w cudzysłowie), a `parametry->>'kolor'` da `bursztynowy` (zwykły tekst).

## 1. Jak działa indeks `GIN (jsonb_path_ops)` i operator zawierania `@>`

W PostgreSQL `json` przechowuje surowy tekst (parsowany przy każdym odczycie pola), a **`jsonb`** postać binarną po rozbiorze. Traci przy tym kolejność kluczy, białe znaki i powtórzone klucze, ale można go zaindeksować indeksem **`GIN`** (*Generalized Inverted Index*). To indeks odwrócony: dla każdego elementu dokumentu przechowuje listę wierszy, w których występuje.

W naszym schemacie [`sql/01-sip-pelny-schemat.sql`](../02-modelowanie/sql/01-sip-pelny-schemat.sql) jest wariant tego indeksu ograniczony do jednego zastosowania:

```sql
CREATE INDEX idx_tablice_parametry_gin
    ON sip.tablice USING gin (parametry jsonb_path_ops);
```

Klasa operatorów **`jsonb_path_ops`** zapisuje skrót każdej pełnej ścieżki `klucz → wartość`, a domyślna `jsonb_ops` osobno klucze i wartości. Indeks jest przez to zwykle mniejszy i dokładniejszy, ale obsługuje tylko operator zawierania **`@>`** i zapytania JSONPath, a nie `?`. Operator `@>` pyta *„czy lewy dokument zawiera wszystkie pary klucz–wartość z prawego?”*:

```sql
-- Korzysta z indeksu GIN (jsonb_path_ops)!
SELECT kod, parametry->>'wiersze' AS wiersze
FROM sip.tablice
WHERE parametry @> '{"typ_matrycy": "LED", "kolor": "bursztynowy"}'
ORDER BY kod;
```

Wynik z PostgreSQL 17:

```text
     kod      | wiersze
--------------+---------
 TAB-CENTR-01 | 6
 TAB-OCHOT-01 | 4
(2 rows)
```

> **Pułapka (`->>` w `WHERE` omija indeks `GIN`):** operator `->` zwraca pod-obiekt `jsonb`, a **`->>` wyciąga wartość jako `text`**. Jeśli napiszesz w `WHERE`:
> `WHERE parametry->>'kolor' = 'bursztynowy'`
> to **żaden indeks `GIN` na kolumnie `parametry` nie zostanie użyty** (`Seq Scan`): indeks obsługuje tylko operatory swojej klasy, a tu porównujesz tekst. Zamiast tego pisz **`WHERE parametry @> '{"kolor": "bursztynowy"}'`** (albo załóż indeks wyrażeniowy B-Tree `ON sip.tablice ((parametry->>'kolor'))`, jeśli filtrujesz tylko po tym jednym polu). Na małej tabeli, takiej jak nasza, planer i tak wybierze `Seq Scan`; różnicę widać dopiero przy większej liczbie wierszy.

*(Uwaga: jeśli potrzebujesz także operatora sprawdzania samego istnienia klucza `parametry ? 'jasnosc_nit'`, użyj domyślnego `USING gin (parametry)` bez `jsonb_path_ops`).*

## 2. Częściowa modyfikacja `JSONB` i praca z tablicami SQL

Gdy serwisant włącza syntezator mowy `tts` w tablicy `TAB-OCHOT-01`, nie trzeba pobierać dokumentu do aplikacji i odsyłać go w całości. To także kwestia poprawności: gdy dwie osoby pobiorą ten sam dokument i odeślą swoje wersje, druga skasuje zmianę pierwszej. Klucze najwyższego poziomu zmienia operator **`||`**, głębsze ścieżki funkcja `jsonb_set`, a operator `-` usuwa klucz:

```sql
-- Nadpisanie / dodanie klucza na najwyższym poziomie:
UPDATE sip.tablice
SET parametry = parametry || '{"tts": true, "firmware": "2.4.1"}'::jsonb
WHERE kod = 'TAB-OCHOT-01';
```

`||` nie scala obiektów zagnieżdżonych: `'{"a": {"x": 1, "y": 2}}' || '{"a": {"x": 5}}'` daje `{"a": {"x": 5}}` i gubi `y`. Do zmiany jednej wartości w głębi służy `jsonb_set(dokument, ścieżka, nowa_wartość)`: `jsonb_set('{"a": {"x": 1, "y": 2}}', '{a,x}', '5')` daje `{"a": {"x": 5, "y": 2}}`. Ścieżkę zapisuje się jako listę kluczy w nawiasach klamrowych, a nowa wartość musi być poprawnym JSON-em (napis w cudzysłowie: `'"LED"'`). Baza zapisuje też za każdym razem cały dokument, więc często zmieniane pole lepiej trzymać w osobnej kolumnie.

**Tablica PostgreSQL** (np. `text[]` lub `bigint[]`) przydaje się głównie jako parametr zapytania, zamiast budowania listy `IN ($1, $2, $3, ...)`. Tekst zapytania jest stały niezależnie od liczby elementów, więc przygotowany plan nadaje się do ponownego użycia. Pusta tablica daje pusty wynik, a `IN ()` byłoby błędem składni:

```sql
-- Stałe, jedno zapytanie z parametrem $1 typu text[] (pgx obsługuje []string natywnie!):
SELECT id, numer, typ
FROM sip.linie
WHERE numer = ANY($1::text[]);
```

## 3. Składanie zagnieżdżonego payloadu API w jednym zapytaniu (`jsonb_agg`)

**Problem N+1** to sytuacja, w której aplikacja jednym zapytaniem pobiera listę, a potem dla każdego elementu wykonuje następne. Dla 50 przystanków to 51 zapytań i 51 podróży przez sieć. `jsonb_build_object` tworzy obiekt z par klucz, wartość, a `jsonb_agg` zbiera wartości z wielu wierszy w jedną tablicę, tak jak `count` zbiera je w liczbę.

Gdy endpoint API ma zwrócić wariant trasy razem z uporządkowaną tablicą jego przystanków, zamiast wykonywać dodatkowe zapytania w pętli (N+1), możesz złożyć strukturę `jsonb` w bazie. Kolejność elementów gwarantuje dopiero `ORDER BY wp.kolejnosc` wewnątrz `jsonb_agg`:

```sql
SELECT jsonb_build_object(
    'linia', l.numer,
    'kierunek', w.kierunek,
    'przystanki', coalesce(
        jsonb_agg(
            jsonb_build_object(
                'kolejnosc', wp.kolejnosc,
                'nazwa', p.nazwa,
                'czas_min', wp.czas_min
            ) ORDER BY wp.kolejnosc
        ) FILTER (WHERE wp.przystanek_id IS NOT NULL),
        '[]'::jsonb
    )
) AS payload_api
FROM sip.warianty_trasy w
JOIN sip.linie l ON l.id = w.linia_id
LEFT JOIN sip.wariant_przystanki wp ON wp.wariant_id = w.id
LEFT JOIN sip.przystanki p ON p.id = wp.przystanek_id
WHERE w.id = 1
GROUP BY w.id, l.numer, w.kierunek;
```

Wynik z PostgreSQL 17:

```json
{
  "linia": "175",
  "kierunek": "Lotnisko Chopina",
  "przystanki": [
    {"nazwa": "Dworzec Centralny", "czas_min": 0, "kolejnosc": 1},
    {"nazwa": "Plac Narutowicza", "czas_min": 6, "kolejnosc": 2},
    {"nazwa": "Lotnisko Chopina", "czas_min": 22, "kolejnosc": 3}
  ]
}
```

Przy `LEFT JOIN` wariant bez przystanków ma jeden wiersz z samymi `NULL`. Bez `FILTER` wynikiem byłaby tablica z jednym pustym obiektem: `[{"nazwa": null, "czas_min": null, "kolejnosc": null}]`. `FILTER` go odrzuca, ale wtedy `jsonb_agg` zwraca `NULL`, dlatego potrzebny jest jeszcze `coalesce(..., '[]'::jsonb)`.

Ceną tego podejścia jest kształt odpowiedzi API zapisany w SQL: zmiana nazwy pola wymaga zmiany zapytania, a kompilator Go nie sprawdzi typów. Dla prostych struktur równie dobre są dwa zapytania z `= ANY(...)` (moduł 8).

## Ćwiczenia

1. **Rzutowanie liczby z `JSONB`:** chcesz znaleźć wszystkie tablice LCD o jasności `jasnosc_nit >= 2000`. Dlaczego `WHERE parametry @> '{"jasnosc_nit": 2000}'` nie zastąpi porównania `>=` i jak napiszesz ten warunek (z indeksem częściowym B-Tree)?
2. **Usuwanie klucza z `JSONB`:** napisz polecenie `UPDATE`, które usunie przestarzały klucz `'kolor'` ze wszystkich dokumentów `parametry` w `sip.tablice`, które go posiadają.

<details><summary>Rozwiązania referencyjne</summary>

1. Operator `@>` sprawdza dokładne zawieranie pod-drzewa (równość wartości), a nie nierówności liczbowe `<` / `>=`. Do zapytań zakresowych na konkretnym polu JSONB rzutujesz wartość tekstową `->>` na `integer` i zakładasz częściowy indeks wyrażeniowy B-Tree:
   ```sql
   CREATE INDEX idx_tablice_jasnosc
       ON sip.tablice (((parametry->>'jasnosc_nit')::int))
       WHERE parametry ? 'jasnosc_nit';

   SELECT kod FROM sip.tablice
   WHERE parametry ? 'jasnosc_nit'
     AND (parametry->>'jasnosc_nit')::int >= 2000;
   ```

   Rzutowanie działa tylko wtedy, gdy każda wartość jest liczbą całkowitą. Jeden dokument z `"jasnosc_nit": "duża"` uniemożliwi założenie indeksu, a po jego założeniu taki zapis zostanie odrzucony. Regułę lepiej zapisać jawnie jako `CHECK (jsonb_typeof(parametry->'jasnosc_nit') = 'number')`; brak klucza przejdzie, bo warunek da wtedy `NULL`.
2. Operator `- 'klucz'` usuwa wskazane pole z obiektu `jsonb`:
   ```sql
   UPDATE sip.tablice
   SET parametry = parametry - 'kolor'
   WHERE parametry ? 'kolor';
   ```

</details>

## Ściągawka

| Operator / funkcja | Co robi | Wsparcie indeksu |
|---|---|---|
| `parametry @> '{"tts": true}'` | Sprawdza zawieranie par klucz–wartość | `GIN (parametry jsonb_path_ops)` lub domyślny `GIN` |
| `parametry ? 'jasnosc_nit'` | Sprawdza, czy klucz istnieje na najwyższym poziomie | Domyślny `GIN (parametry)` |
| `parametry->>'kolor'` | Zwraca wartość pola jako `text` | Wymaga indeksu wyrażeniowego B-Tree `((parametry->>'kolor'))` |
| `parametry \|\| '{"a": 1}'` / `parametry - 'a'` | Aktualizuje / usuwa klucz obiektu `jsonb` | — |
| `WHERE id = ANY($1::bigint[])` | Stałe zapytanie zamiast listy `IN (...)` o zmiennej długości | Zwykły indeks `B-Tree` na `id` |

## Podsumowanie

1. Aby korzystać z indeksu `GIN` na kolumnie `JSONB`, pisz warunki zawierania `parametry @> '{"klucz": "wartosc"}'` zamiast porównań tekstowych `parametry->>'klucz' = 'wartosc'`.
2. Zamiast budować zapytania `IN ($1, $2, ...)`, przekazuj slice jako jeden parametr `= ANY($1::bigint[])`.
3. Podczas budowania tablic przez `jsonb_agg` przy `LEFT JOIN` pamiętaj o `FILTER (WHERE ... IS NOT NULL)` i `coalesce(..., '[]'::jsonb)`, aby brak elementów dał `[]`, a nie tablicę z pustym obiektem.

<!-- nawigacja -->

---

**Poprzedni moduł:** [2. Funkcje oknowe (Window Functions)](02-window-functions.md) · **Następny moduł:** [4. Widoki, widoki zmaterializowane i kolumny generowane](04-widoki-materializowane.md) · [Spis treści](../README.md#część-3-zaawansowany-sql-indeksy-i-wydajność)
