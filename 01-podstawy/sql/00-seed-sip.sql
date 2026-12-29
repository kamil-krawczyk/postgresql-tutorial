-- Mała, czytelna baza Systemu Informacji Pasażerskiej (SIP) do nauki SQL od zera.
-- Uruchom w psql: \i sql/00-seed-sip.sql

CREATE SCHEMA IF NOT EXISTS sip;
SET search_path TO sip, public;

DROP TABLE IF EXISTS wykonane_kursy;
DROP TABLE IF EXISTS wariant_przystanki;
DROP TABLE IF EXISTS warianty_trasy;
DROP TABLE IF EXISTS przystanki;
DROP TABLE IF EXISTS linie;

CREATE TABLE linie (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    numer       text NOT NULL UNIQUE,
    typ         text NOT NULL CHECK (typ IN ('autobus', 'tramwaj')),
    aktywna     boolean NOT NULL DEFAULT true
);

CREATE TABLE przystanki (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kod         text NOT NULL UNIQUE,
    nazwa       text NOT NULL,
    dzielnica   text,                    -- może być NULL (nieznana/poza miastem)
    na_zadanie  boolean NOT NULL DEFAULT false
);

CREATE TABLE warianty_trasy (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id    bigint NOT NULL REFERENCES linie(id),
    kierunek    text NOT NULL
);

CREATE TABLE wariant_przystanki (
    wariant_id    bigint NOT NULL REFERENCES warianty_trasy(id) ON DELETE CASCADE,
    kolejnosc     smallint NOT NULL CHECK (kolejnosc > 0),
    przystanek_id bigint NOT NULL REFERENCES przystanki(id),
    czas_min      smallint NOT NULL DEFAULT 0 CHECK (czas_min >= 0),
    PRIMARY KEY (wariant_id, kolejnosc)
);

CREATE TABLE wykonane_kursy (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id        bigint NOT NULL REFERENCES linie(id),
    pojazd_nr       text NOT NULL,
    opoznienie_sec  integer,             -- może być NULL (brak pomiaru GPS!)
    odjazd_o        timestamptz NOT NULL
);

-- Dane startowe: 4 linie
INSERT INTO linie (numer, typ, aktywna) VALUES
    ('175', 'autobus', true),
    ('504', 'autobus', true),
    ('9',   'tramwaj', true),
    ('N32', 'autobus', false);

-- 6 przystanków (celowo jeden z dzielnica = NULL do ćwiczeń z NULL!)
INSERT INTO przystanki (kod, nazwa, dzielnica, na_zadanie) VALUES
    ('CENTR-01', 'Dworzec Centralny', 'Śródmieście', false),
    ('RONDO-01', 'Rondo ONZ',         'Wola',        false),
    ('OCHOT-01', 'Plac Narutowicza',  'Ochota',      false),
    ('MOKOT-01', 'Rondo Unii',        'Mokotów',     false),
    ('LOTN-01',  'Lotnisko Chopina',  NULL,          false),
    ('ZAEJ-01',  'Zajezdnia Południe','Mokotów',     true);

-- 3 warianty tras
INSERT INTO warianty_trasy (linia_id, kierunek) VALUES
    (1, 'Lotnisko Chopina'),     -- id=1 (linia 175)
    (1, 'Plac Piłsudskiego'),    -- id=2 (linia 175)
    (3, 'Okęcie');               -- id=3 (linia 9)

-- Kolejność przystanków na wariancie 1 (linia 175 -> Lotnisko)
INSERT INTO wariant_przystanki (wariant_id, kolejnosc, przystanek_id, czas_min) VALUES
    (1, 1, 1, 0),   -- Dworzec Centralny (0 min)
    (1, 2, 3, 6),   -- Plac Narutowicza (6 min)
    (1, 3, 5, 22),  -- Lotnisko Chopina (22 min)
    (3, 1, 1, 0),   -- Linia 9: Dworzec Centralny
    (3, 2, 3, 5);   -- Linia 9: Plac Narutowicza

-- Wykonane kursy (jeden z opoznienie_sec = NULL)
INSERT INTO wykonane_kursy (linia_id, pojazd_nr, opoznienie_sec, odjazd_o) VALUES
    (1, 'BUS-101', 0,    '2026-12-19 08:00:00+00'),
    (1, 'BUS-102', 240,  '2026-12-19 08:15:00+00'),
    (1, 'BUS-101', 60,   '2026-12-19 08:30:00+00'),
    (2, 'BUS-205', 420,  '2026-12-19 08:10:00+00'),
    (3, 'TRM-009', -30,  '2026-12-19 08:05:00+00'),
    (3, 'TRM-009', NULL, '2026-12-19 08:20:00+00');
