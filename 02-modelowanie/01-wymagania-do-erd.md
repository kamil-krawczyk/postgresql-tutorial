---
id: "1"
title: "Od wymagań biznesowych do modelu ERD"
difficulty: "intermediate"
section: "02-modelowanie"
prerequisites:
  - "01-podstawy/05-modyfikacja-danych.md"
---

# 1. Od wymagań biznesowych do modelu ERD

## Informacje o module

- **Poziom trudności:** intermediate
- **Wymagania wstępne:** część 1 ([Fundamenty i SQL](../README.md#część-1-fundamenty-i-sql))
- **Cele nauki:**
  1. Tłumaczyć nieprecyzyjne zdania biznesowe („linia składa się z przystanków”) na precyzyjne encje, krotności relacji (`1:1`, `1:N`, `N:M`) i niezmienniki, których pilnuje baza.
  2. Rozpoznawać moment, w którym tabela łącząca `N:M` staje się osobną encją z własnymi atrybutami i kluczem głównym.
  3. Zbudować diagram **ERD** rdzenia Systemu Informacji Pasażerskiej (SIP), gotowy do rozwinięcia w plik [`sql/01-sip-pelny-schemat.sql`](sql/01-sip-pelny-schemat.sql).

---

Błąd w modelu danych jest drogi, bo po wdrożeniu trzeba zmienić nie tylko kod, ale też zebrane dane. Łatwo go popełnić na samym początku: zamawiający mówi *„autobus linii 175 zatrzymuje się na przystankach”*, a programista bez dalszych pytań tworzy tabelę `linia_przystanki(linia_id, przystanek_id)`. Miesiąc później okazuje się, że linia 175 jeździ w **dwóch kierunkach**, wieczorem ma **kursy skrócone do zajezdni**, a linia okrężna odwiedza ten sam przystanek **dwa razy w ramach jednego przejazdu**.

Dlatego przed pierwszym `CREATE TABLE` ustalamy **encje** (rzeczy, o których system przechowuje dane), relacje między nimi oraz **niezmienniki**, czyli reguły, które mają być spełnione przez cały czas. Wynik zapisujemy na diagramie **ERD** (*entity-relationship diagram*).

Trzy pojęcia, których będziemy używać. **Encja** to rodzaj rzeczy mający własną tożsamość, np. linia albo przystanek; w bazie staje się zwykle tabelą. **Atrybut** to jej cecha, np. nazwa przystanku, czyli kolumna. **Relacja** to powiązanie między encjami, np. „linia ma warianty trasy”. (Uwaga na słowo „relacja”: w modelowaniu oznacza powiązanie, a w dokumentacji PostgreSQL także samą tabelę). Schemat zapisujemy potem w **DDL** (*Data Definition Language*), czyli tej części SQL, która tworzy i zmienia struktury: `CREATE`, `ALTER`, `DROP`.

Od tego modułu pracujemy na większym schemacie z pliku [`sql/01-sip-pelny-schemat.sql`](sql/01-sip-pelny-schemat.sql). Wczytasz go tak samo jak dane w części 1, najlepiej do osobnej bazy, bo tabele o tych samych nazwach mają tu więcej kolumn. W katalogu `02-modelowanie`:

```console
$ podman exec pg-sip createdb -U sip sip_model
$ podman exec -i pg-sip psql -U sip -d sip_model < sql/01-sip-pelny-schemat.sql
$ podman exec -it pg-sip psql -U sip -d sip_model
```

## 1. Jak wydobywać encje i niezmienniki z rozmowy z biznesem

Wymagania rzadko przychodzą w postaci listy tabel. Dostajesz zdania wypowiadane przez ludzi, którzy znają swoją pracę i dlatego pomijają to, co dla nich oczywiste. Twoim zadaniem jest dopytać o przypadki, które model musi obsłużyć. Dobry punkt wyjścia to rzeczowniki z rozmowy (kandydaci na encje) i czasowniki (kandydaci na relacje), a potem pytania o liczebność. **Liczebność** (*cardinality*) mówi, ile wierszy po jednej stronie może odpowiadać jednemu po drugiej: jeden do jednego (`1:1`), jeden do wielu (`1:N`) albo wiele do wielu (`N:M`).

Przy każdym wymaganiu zadaj cztery pytania o liczebność i przypadki szczególne:

1. **Czy relacja jest bezpośrednia, czy brakuje pośrodku pojęcia domenowego?**
   Przystanki nie należą bezpośrednio do „linii `175`”, lecz do konkretnego **wariantu trasy** (np. *175 → Lotnisko Chopina*, *175 → Plac Piłsudskiego*, *175 → Zjazd do Zajezdni*).
2. **Czy relacja jest opcjonalna (`0..1`), czy obowiązkowa (`1..*`)?**
   Każdy wariant trasy **musi** należeć do dokładnie jednej linii (`linia_id bigint NOT NULL REFERENCES sip.linie(id)`), ale nowo postawiony przystanek może jeszcze tymczasowo nie leżeć na żadnym wariancie (`0..*`).
3. **Czy ta sama para może wystąpić więcej niż raz?**
   Na trasie pętlowej (okrężnej) autobus startuje z `Dworca Centralnego` (`kolejnosc = 1`) i kończy na tym samym `Dworcu Centralnym` (`kolejnosc = 18`). Gdyby kluczem głównym tabeli łączącej było `(wariant_id, przystanek_id)`, baza odrzuciłaby pętlę. Pozycję na trasie jednoznacznie wyznacza **`(wariant_id, kolejnosc)`**.
4. **Jakie atrybuty należą do *samej relacji*?**
   Czas przejazdu od początku trasy (`czas_min = 6`) ani dystans (`dystans_m = 2400`) nie są cechą samego przystanku `Plac Narutowicza` (bo inna linia jedzie tam z innej strony), ani cechą całego wariantu — to atrybuty tabeli łączącej **`wariant_przystanki`**.

## 2. Diagram ERD i przełożenie na krotności SQL

```mermaid
erDiagram
    PRZEWOZNIK ||--o{ LINIA : "obsluguje (1:N)"
    LINIA ||--|{ WARIANT_TRASY : "posiada kierunki/warianty (1:N)"
    WARIANT_TRASY ||--|{ WARIANT_PRZYSTANKI : "sklada sie z punktow (1:N)"
    PRZYSTANEK ||--o{ WARIANT_PRZYSTANKI : "wystepuje na pozycji (1:N)"

    PRZEWOZNIK {
        bigint id PK
        text kod UK
        text nazwa
    }
    LINIA {
        bigint id PK
        text numer UK
        text typ
        bigint przewoznik_id FK
    }
    WARIANT_TRASY {
        bigint id PK
        bigint linia_id FK
        text kierunek
    }
    WARIANT_PRZYSTANKI {
        bigint wariant_id PK, FK
        smallint kolejnosc PK
        bigint przystanek_id FK
        smallint czas_min
        integer dystans_m
    }
    PRZYSTANEK {
        bigint id PK
        text kod UK
        text nazwa
    }
```

Symbole przy liniach oznaczają liczebność: `||` to dokładnie jeden, `o{` zero lub więcej, `|{` co najmniej jeden. Czytaj każdą linię w obie strony: przewoźnik obsługuje zero lub więcej linii, a każda linia ma dokładnie jednego przewoźnika. (W skrypcie schematu kolumna `linie.przewoznik_id` dopuszcza `NULL`, więc baza przyjmie też linię bez przewoźnika. Aby było zgodnie z diagramem, należałoby dodać `NOT NULL`). W prostokątach `PK` oznacza klucz główny, `FK` klucz obcy, a `UK` kolumnę unikalną. Na DDL przekładają się tak:

- **`1:N` (`przewoznicy` → `linie`, `linie` → `warianty_trasy`):** klucz obcy **`REFERENCES`** umieszczamy po stronie **„wiele” (`N`)**. Opcjonalność kontroluje `NULL` vs `NOT NULL` na kolumnie klucza obcego. Klucz obcy nie wymusi natomiast „co najmniej jednego” po stronie `N`: baza przyjmie linię bez żadnego wariantu. Tę regułę sprawdza aplikacja, zwykle przy publikacji rozkładu.
- **`N:M` (`warianty_trasy` ↔ `przystanki`):** nie zapisujemy tablicy identyfikatorów, bo jej elementów nie obejmie klucz obcy. Rozbijamy `N:M` na dwie relacje `1:N` spotykające się w tabeli łączącej **`sip.wariant_przystanki`**:

```sql
CREATE TABLE sip.warianty_trasy (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id    bigint NOT NULL REFERENCES sip.linie(id),
    kierunek    text NOT NULL,
    wersja      integer NOT NULL DEFAULT 1,
    updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE sip.wariant_przystanki (
    wariant_id    bigint NOT NULL REFERENCES sip.warianty_trasy(id) ON DELETE CASCADE,
    kolejnosc     smallint NOT NULL CHECK (kolejnosc > 0),
    przystanek_id bigint NOT NULL REFERENCES sip.przystanki(id),
    czas_min      smallint NOT NULL DEFAULT 0 CHECK (czas_min >= 0),
    dystans_m     integer NOT NULL DEFAULT 0 CHECK (dystans_m >= 0),
    PRIMARY KEY (wariant_id, kolejnosc)
);
```

- **A kiedy w ogóle używa się relacji `1:1`?** Rzadko. Dwie rzeczy pozostające zawsze w relacji `1:1` to zazwyczaj kolumny jednej tabeli. Wyjątkiem jest wydzielenie bardzo dużych, rzadko czytanych danych (np. wielomegabajtowy skan PDF schematu dworca w `dworzec_dokumentacja(przystanek_id PK FK, pdf bytea)`) albo danych o zupełnie innych uprawnieniach bezpieczeństwa.

> **Pułapka (`ON DELETE CASCADE` vs `RESTRICT`):** dwa klucze obce w `wariant_przystanki` zachowują się inaczej. Przy `REFERENCES sip.warianty_trasy(id)` jest `ON DELETE CASCADE` (usunięcie roboczego wariantu trasy automatycznie usuwa jego listę punktów), natomiast przy `REFERENCES sip.przystanki(id)` zostało domyślne **`NO ACTION`**: baza nie pozwoli usunąć przystanku, dopóki korzysta z niego choć jeden wariant trasy. `RESTRICT` działa podobnie, ale sprawdza regułę od razu i nie da się go odroczyć do końca transakcji.

## Ćwiczenia

1. **Atrybut na złej encji:** w modelu dodano kolumnę `na_zadanie boolean` wyłącznie do tabeli `sip.przystanki`. Dyspozytor zgłasza, że na przystanku `Zajezdnia Południe` linia dzienna `175` staje obowiązkowo (stały przystanek), ale linia nocna `N32` zatrzymuje się tam tylko *na żądanie*. Gdzie w modelu ERD powinien znaleźć się ten atrybut?
2. **Modelowanie uprawnień kierowców (`N:M`):** kierowca może posiadać uprawnienia na wiele typów taboru (`autobus_12m`, `autobus_przegubowy`, `tramwaj`), a każde uprawnienie ma datę ważności badań. Zaprojektuj tabele i klucz główny tabeli łączącej.

<details><summary>Rozwiązania referencyjne</summary>

1. To atrybut relacji (zależny od konkretnego wariantu na danym przystanku). W `sip.przystanki` może zostać domyślna flaga infrastrukturalna przystanku, ale `sip.wariant_przystanki` powinno mieć kolumnę `na_zadanie boolean` (lub nadpisującą wartość domyślną przystanku), dzięki czemu linia `175` i `N32` mogą traktować ten sam słupek inaczej.
2. Trzy tabele: `kierowcy(id PK, ...)`, `typy_taboru(kod PK, nazwa)` oraz tabela łącząca z atrybutem ważności:
   ```sql
   CREATE TABLE kierowca_uprawnienia (
       kierowca_id   bigint NOT NULL REFERENCES kierowcy(id) ON DELETE CASCADE,
       typ_taboru    text NOT NULL REFERENCES typy_taboru(kod),
       wazne_do      date NOT NULL,
       PRIMARY KEY (kierowca_id, typ_taboru)
   );
   ```

</details>

## Ściągawka

| Relacja w domenie | Reprezentacja w PostgreSQL | Typowy przykład w SIP |
|---|---|---|
| **`1:N` (obowiązkowa)** | `rodzic_id bigint NOT NULL REFERENCES rodzic(id)` po stronie `N` | `warianty_trasy.linia_id → linie.id` |
| **`1:N` (opcjonalna)** | `rodzic_id bigint REFERENCES rodzic(id)` (`NULL` dozwolony) | `przystanki.parent_id → przystanki.id` |
| **`N:M` (z atrybutami)** | Osobna tabela łącząca z dwoma FK i złożonym `PRIMARY KEY` | `wariant_przystanki (wariant_id, kolejnosc)` |
| **`1:1` (wydzielony detal)** | `rodzic_id bigint PRIMARY KEY REFERENCES rodzic(id)` | Osobna tabela ciężkich załączników lub danych tajnych |

## Podsumowanie

1. Zanim napiszesz DDL, wypisz encje i sprawdź model pytaniami o trasy dwukierunkowe, pętle okrężne i atrybuty leżące na styku dwóch encji.
2. Relacje `N:M` często mają własne dane (`kolejnosc`, `czas_min`, `wazne_do`) — nadawaj tabelom łączącym czytelne nazwy domenowe i klucz główny zgodny z tym, co jednoznacznie wyznacza wiersz.
3. `ON DELETE CASCADE` stosuj do części, które nie istnieją bez rodzica; przy współdzielonych słownikach i encjach głównych zostaw domyślne `NO ACTION`.

<!-- nawigacja -->

---

**Poprzednia część:** [1. Fundamenty i SQL](../01-podstawy/05-modyfikacja-danych.md) · **Następny moduł:** [2. Normalizacja (1NF–3NF/BCNF) — *dlaczego* dzielimy tabele](02-normalizacja.md) · [Spis treści](../README.md#część-2-projektowanie-schematów-i-domena-sip)
