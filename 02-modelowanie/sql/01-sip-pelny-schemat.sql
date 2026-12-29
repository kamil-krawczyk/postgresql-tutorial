-- Kompletny, spójny schemat Systemu Informacji Pasażerskiej (SIP)
-- używany w częściach 2–6 tutorialu PostgreSQL.
-- Uruchomienie na PostgreSQL 17: psql -v ON_ERROR_STOP=1 -U postgres -f sql/01-sip-pelny-schemat.sql

CREATE SCHEMA IF NOT EXISTS sip;
CREATE SCHEMA IF NOT EXISTS audit;
SET search_path TO sip, public;

CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS unaccent;

DROP TABLE IF EXISTS audit.zmiany CASCADE;
DROP TABLE IF EXISTS sip.outbox CASCADE;
DROP TABLE IF EXISTS sip.pozycje_pojazdow CASCADE;
DROP TABLE IF EXISTS sip.komunikaty CASCADE;
DROP TABLE IF EXISTS sip.tablice CASCADE;
DROP TABLE IF EXISTS sip.wykonane_kursy CASCADE;
DROP TABLE IF EXISTS sip.czasy_przystankow CASCADE;
DROP TABLE IF EXISTS sip.kursy CASCADE;
DROP TABLE IF EXISTS sip.wersje_rozkladu CASCADE;
DROP TABLE IF EXISTS sip.wyjatki_kalendarza CASCADE;
DROP TABLE IF EXISTS sip.kalendarze CASCADE;
DROP TABLE IF EXISTS sip.wariant_przystanki CASCADE;
DROP TABLE IF EXISTS sip.warianty_trasy CASCADE;
DROP TABLE IF EXISTS sip.przystanki CASCADE;
DROP TABLE IF EXISTS sip.linie CASCADE;
DROP TABLE IF EXISTS sip.przewoznicy CASCADE;

CREATE TABLE sip.przewoznicy (
    id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kod     text NOT NULL UNIQUE,
    nazwa   text NOT NULL
);

CREATE TABLE sip.linie (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    numer          text NOT NULL UNIQUE,
    typ            text NOT NULL CHECK (typ IN ('autobus', 'tramwaj')),
    przewoznik_id  bigint REFERENCES sip.przewoznicy(id),
    aktywna        boolean NOT NULL DEFAULT true
);

CREATE TABLE sip.przystanki (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kod         text NOT NULL UNIQUE,
    nazwa       text NOT NULL,
    dzielnica   text,
    na_zadanie  boolean NOT NULL DEFAULT false,
    parent_id   bigint REFERENCES sip.przystanki(id)
);
CREATE INDEX idx_przystanki_parent ON sip.przystanki (parent_id);

CREATE TABLE sip.warianty_trasy (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id    bigint NOT NULL REFERENCES sip.linie(id),
    kierunek    text NOT NULL,
    wersja      integer NOT NULL DEFAULT 1,
    updated_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_warianty_linia ON sip.warianty_trasy (linia_id);

CREATE TABLE sip.wariant_przystanki (
    wariant_id    bigint NOT NULL REFERENCES sip.warianty_trasy(id) ON DELETE CASCADE,
    kolejnosc     smallint NOT NULL CHECK (kolejnosc > 0),
    przystanek_id bigint NOT NULL REFERENCES sip.przystanki(id),
    czas_min      smallint NOT NULL DEFAULT 0 CHECK (czas_min >= 0),
    dystans_m     integer NOT NULL DEFAULT 0 CHECK (dystans_m >= 0),
    PRIMARY KEY (wariant_id, kolejnosc) DEFERRABLE INITIALLY IMMEDIATE
);
CREATE INDEX idx_wariant_przystanki_przystanek ON sip.wariant_przystanki (przystanek_id);

CREATE TABLE sip.kalendarze (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    nazwa        text NOT NULL,
    dni_tygodnia boolean[7] NOT NULL CHECK (array_length(dni_tygodnia, 1) = 7),
    okres        daterange NOT NULL CHECK (NOT isempty(okres))
);

CREATE TABLE sip.wyjatki_kalendarza (
    kalendarz_id bigint NOT NULL REFERENCES sip.kalendarze(id) ON DELETE CASCADE,
    data         date NOT NULL,
    typ          smallint NOT NULL CHECK (typ IN (1, 2)),
    PRIMARY KEY (kalendarz_id, data)
);

CREATE TABLE sip.wersje_rozkladu (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id        bigint NOT NULL REFERENCES sip.linie(id),
    status          text NOT NULL CHECK (status IN ('draft', 'published', 'archived')),
    okres           daterange NOT NULL CHECK (NOT isempty(okres)),
    opublikowano_o  timestamptz,
    EXCLUDE USING gist (linia_id WITH =, okres WITH &&) WHERE (status = 'published')
);

CREATE TABLE sip.kursy (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    wariant_id   bigint NOT NULL REFERENCES sip.warianty_trasy(id),
    kalendarz_id bigint NOT NULL REFERENCES sip.kalendarze(id),
    oznaczenie   text NOT NULL
);
CREATE INDEX idx_kursy_wariant ON sip.kursy (wariant_id);
CREATE INDEX idx_kursy_kalendarz ON sip.kursy (kalendarz_id);

CREATE TABLE sip.czasy_przystankow (
    kurs_id       bigint NOT NULL REFERENCES sip.kursy(id) ON DELETE CASCADE,
    kolejnosc     smallint NOT NULL CHECK (kolejnosc > 0),
    przystanek_id bigint NOT NULL REFERENCES sip.przystanki(id),
    przyjazd      interval NOT NULL,
    odjazd        interval NOT NULL,
    CHECK (odjazd >= przyjazd),
    PRIMARY KEY (kurs_id, kolejnosc)
);
CREATE INDEX idx_czasy_przystankow_przystanek ON sip.czasy_przystankow (przystanek_id);

CREATE TABLE sip.wykonane_kursy (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    linia_id        bigint NOT NULL REFERENCES sip.linie(id),
    pojazd_nr       text NOT NULL,
    opoznienie_sec  integer,
    odjazd_o        timestamptz NOT NULL
);
CREATE INDEX idx_wykonane_kursy_linia_odjazd ON sip.wykonane_kursy (linia_id, odjazd_o);

CREATE TABLE sip.tablice (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    przystanek_id bigint NOT NULL REFERENCES sip.przystanki(id),
    kod           text NOT NULL UNIQUE,
    parametry     jsonb NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX idx_tablice_parametry_gin ON sip.tablice USING gin (parametry jsonb_path_ops);

CREATE TABLE sip.komunikaty (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tresc         text NOT NULL,
    linia_id      bigint REFERENCES sip.linie(id),
    przystanek_id bigint REFERENCES sip.przystanki(id),
    aktywny       boolean NOT NULL DEFAULT true,
    utworzono_o   timestamptz NOT NULL DEFAULT now(),
    CHECK (num_nonnulls(linia_id, przystanek_id) = 1)
);
CREATE INDEX idx_komunikaty_keyset ON sip.komunikaty (utworzono_o DESC, id DESC);
CREATE INDEX idx_komunikaty_aktywne ON sip.komunikaty (linia_id) WHERE aktywny = true;

CREATE TABLE sip.pozycje_pojazdow (
    id               bigint GENERATED ALWAYS AS IDENTITY,
    pojazd_id        bigint NOT NULL,
    linia_id         bigint NOT NULL,
    zarejestrowano_o timestamptz NOT NULL,
    opoznienie_sec   integer NOT NULL DEFAULT 0,
    PRIMARY KEY (id, zarejestrowano_o)
) PARTITION BY RANGE (zarejestrowano_o);

CREATE TABLE sip.pozycje_2026_11
    PARTITION OF sip.pozycje_pojazdow
    FOR VALUES FROM ('2026-11-01 00:00+00') TO ('2026-12-01 00:00+00');

CREATE TABLE sip.pozycje_2026_12
    PARTITION OF sip.pozycje_pojazdow
    FOR VALUES FROM ('2026-12-01 00:00+00') TO ('2027-01-01 00:00+00');

CREATE TABLE sip.outbox (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    typ_zdarzenia  text NOT NULL,
    payload        jsonb NOT NULL,
    utworzono_o    timestamptz NOT NULL DEFAULT now(),
    zablokowano_do timestamptz, -- dzierżawa workera, który właśnie wysyła zdarzenie
    wyslano_o      timestamptz
);
CREATE INDEX idx_outbox_oczekujace ON sip.outbox (id) WHERE wyslano_o IS NULL;

CREATE TABLE audit.zmiany (
    id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tabela    text NOT NULL,
    rekord_id text NOT NULL,
    akcja     text NOT NULL CHECK (akcja IN ('INSERT', 'UPDATE', 'DELETE')),
    autor     text,
    przed     jsonb,
    po        jsonb,
    kiedy     timestamptz NOT NULL DEFAULT now()
);

-- Dane startowe spójne z 00-seed-sip.sql + rozszerzenia dla części 2–4:
INSERT INTO sip.przewoznicy (kod, nazwa) VALUES
    ('MZA', 'Miejskie Zakłady Autobusowe'),
    ('TW',  'Tramwaje Warszawskie');

INSERT INTO sip.linie (numer, typ, przewoznik_id, aktywna) VALUES
    ('175', 'autobus', 1, true),
    ('504', 'autobus', 1, true),
    ('9',   'tramwaj', 2, true),
    ('N32', 'autobus', 1, false);

INSERT INTO sip.przystanki (kod, nazwa, dzielnica, na_zadanie, parent_id) VALUES
    ('CENTR-00', 'Dworzec Centralny',          'Śródmieście', false, NULL), -- id=1
    ('RONDO-01', 'Rondo ONZ',                  'Wola',        false, NULL), -- id=2
    ('OCHOT-01', 'Plac Narutowicza',           'Ochota',      false, NULL), -- id=3
    ('MOKOT-01', 'Rondo Unii',                 'Mokotów',     false, NULL), -- id=4
    ('LOTN-01',  'Lotnisko Chopina',           NULL,          false, NULL), -- id=5
    ('ZAEJ-01',  'Zajezdnia Południe',         'Mokotów',     true,  NULL), -- id=6
    ('CENTR-P1', 'Dworzec Centralny - Peron 1','Śródmieście', false, 1),    -- id=7
    ('CENTR-01', 'Dworzec Centralny 01',       'Śródmieście', false, 7),    -- id=8
    ('CENTR-02', 'Dworzec Centralny 02',       'Śródmieście', false, 7);    -- id=9

INSERT INTO sip.warianty_trasy (linia_id, kierunek) VALUES
    (1, 'Lotnisko Chopina'),  -- id=1 (175)
    (1, 'Plac Piłsudskiego'), -- id=2 (175)
    (3, 'Okęcie'),            -- id=3 (9)
    (4, 'Lotnisko Chopina (nocny)'); -- id=4 (N32)

INSERT INTO sip.wariant_przystanki (wariant_id, kolejnosc, przystanek_id, czas_min, dystans_m) VALUES
    (1, 1, 1, 0,  0),
    (1, 2, 3, 6,  2400),
    (1, 3, 5, 22, 8900),
    (3, 1, 1, 0,  0),
    (3, 2, 3, 5,  2300),
    (4, 1, 1, 0,  0),
    (4, 2, 3, 12, 2400),
    (4, 3, 4, 27, 5600),
    (4, 4, 5, 45, 8900);

INSERT INTO sip.kalendarze (nazwa, dni_tygodnia, okres) VALUES
    ('Dni robocze',        ARRAY[true,true,true,true,true,false,false], '[2026-09-01,2027-01-01)'),
    ('Soboty',             ARRAY[false,false,false,false,false,true,false], '[2026-09-01,2027-01-01)'),
    ('Niedziele i święta', ARRAY[false,false,false,false,false,false,true], '[2026-09-01,2027-01-01)');

INSERT INTO sip.wyjatki_kalendarza (kalendarz_id, data, typ) VALUES
    (1, '2026-12-25', 2),
    (3, '2026-12-25', 1);

INSERT INTO sip.wersje_rozkladu (linia_id, status, okres, opublikowano_o) VALUES
    (1, 'published', '[2026-09-01,2027-01-01)', '2026-08-20 10:00:00+00'),
    (1, 'draft',     '[2026-12-15,2027-03-01)', NULL);

INSERT INTO sip.kursy (wariant_id, kalendarz_id, oznaczenie) VALUES
    (4, 1, 'N32-2350'); -- id=1 (nocny kurs przechodzący przez północ!)

INSERT INTO sip.czasy_przystankow (kurs_id, kolejnosc, przystanek_id, przyjazd, odjazd) VALUES
    (1, 1, 1, INTERVAL '23:50:00', INTERVAL '23:50:00'),
    (1, 2, 3, INTERVAL '24:01:00', INTERVAL '24:02:00'),
    (1, 3, 4, INTERVAL '24:16:00', INTERVAL '24:17:00'),
    (1, 4, 5, INTERVAL '24:35:00', INTERVAL '24:35:00');

INSERT INTO sip.wykonane_kursy (linia_id, pojazd_nr, opoznienie_sec, odjazd_o) VALUES
    (1, 'BUS-101', 0,    '2026-12-19 08:00:00+00'),
    (1, 'BUS-102', 240,  '2026-12-19 08:15:00+00'),
    (1, 'BUS-101', 60,   '2026-12-19 08:30:00+00'),
    (2, 'BUS-205', 420,  '2026-12-19 08:10:00+00'),
    (3, 'TRM-009', -30,  '2026-12-19 08:05:00+00'),
    (3, 'TRM-009', NULL, '2026-12-19 08:20:00+00');

INSERT INTO sip.tablice (przystanek_id, kod, parametry) VALUES
    (8, 'TAB-CENTR-01', '{"typ_matrycy": "LED", "kolor": "bursztynowy", "wiersze": 6, "tts": true}'),
    (9, 'TAB-CENTR-02', '{"typ_matrycy": "LCD", "jasnosc_nit": 2500, "tts": true}'),
    (3, 'TAB-OCHOT-01', '{"typ_matrycy": "LED", "kolor": "bursztynowy", "wiersze": 4, "tts": false}');

INSERT INTO sip.komunikaty (tresc, linia_id, przystanek_id, aktywny, utworzono_o) VALUES
    ('Objazd linii 175 przez ul. Żwirki i Wigury', 1, NULL, true,  '2026-12-19 07:30:00+00'),
    (' Czasowe wyłączenie peronu 1 na Dw. Centralnym', NULL, 7, true, '2026-12-19 08:00:00+00'),
    ('Zakończono remont torowiska linii 9', 3, NULL, false, '2026-12-18 16:00:00+00');

INSERT INTO sip.pozycje_pojazdow (pojazd_id, linia_id, zarejestrowano_o, opoznienie_sec) VALUES
    (101, 1, '2026-12-19 08:25:00+00', 45),
    (101, 1, '2026-12-19 08:29:30+00', 60),
    (205, 2, '2026-12-19 08:28:00+00', 410);
