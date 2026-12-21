-- 064_qualitaet_zahlungsdifferenz.sql — Qualitätsschicht für belastbare Kürzungszahlen
--
-- Befund (Abgleich 21.12.2026): „Kürzung = Rechnung − erste Zahlung" (sql/032) ist
-- nur ein SIGNAL. Bei 190 von 238 Fällen kam später mehr Geld; die Buchhaltung kann
-- eine echte Kürzung nicht von einer Teilzahlung/einem Vorschuss unterscheiden.
-- Daher:
--   * Die Differenz heißt hier ehrlich „Zahlungsdifferenz".
--   * Als KÜRZUNG zählt sie nur mit Beleg (Belegstufe):
--       1. pipedrive        — Pipedrive-Feld „Zahlungsdifferenz" (von einem Menschen gesetzt)
--       2. ausbuchungsgrund — Ausbuchungsgrund 71 (Teilschuld) ⇒ Haftungsquote
--       3. schreiben        — zugeordnetes Kürzungsschreiben (raw.kuerzungsschreiben)
--       4. ausbuchungsgrund — Ausbuchungsgrund 69/70/72/73/74 ⇒ Kürzung
--     Alles andere ist UNGEKLAERT und fließt in keine Kürzungskennzahl.
--   * Prüfregeln (marts.v_qualitaet_befunde) gleichen die Quellen gegeneinander ab.
--
-- Pipedrive-Feld „Zahlungsdifferenz" (enum, angelegt 21.12.2026):
--   d75cf732ed9a6604de74807f85983dab67871522
--   85 Kürzung: Grundhonorar            86 Kürzung: Nebenkosten
--   87 Kürzung: Grundhonorar und Nebenkosten
--   88 Kürzung: Einwände gegen das Gutachten
--   89 Kürzung: Ablehnung / fehlender Nachweis
--   90 Kürzung: ohne Begründung         91 Kürzung: sonstiger Grund
--   92 Haftungsquote                    93 Teilzahlung / Vorschuss (keine Kürzung)
--   94 Sonstiges (keine Kürzung)
--
-- Domänenregeln (CLAUDE.md): brutto, null ≠ 0, Kürzung ≠ Ausbuchung ≠ Haftungsquote,
-- MwSt-Einbehalt ist keine Kürzung. DSGVO: keine Namen, keine Schadennummern.

-- === Pipedrive-Klassifizierung je Deal =======================================
CREATE OR REPLACE VIEW core.fact_zahlungsdifferenz_art AS
SELECT
  d.id                                                                       AS deal_id,
  upper(regexp_replace(d.payload->>'title', '\s', '', 'g'))                  AS aktenzeichen,
  (d.payload->'custom_fields'->'d75cf732ed9a6604de74807f85983dab67871522'->>'id')::int AS differenz_art_id,
  d.payload->'custom_fields'->'d75cf732ed9a6604de74807f85983dab67871522'->>'label'     AS differenz_art
FROM raw.pipedrive_deals d
WHERE NOT EXISTS (SELECT 1 FROM raw.pipedrive_deal_deleted x WHERE x.id = d.id)
  AND upper(regexp_replace(d.payload->>'title', '\s', '', 'g')) ~ '^\d{4}/\d+TG$';

-- === Fall-Klärung: jede Zahlungsdifferenz mit Art und Beleg ==================
-- Grain: ein Aktenzeichen. Umfang: erste Zahlung ab 2024, Deal gewonnen ODER offen.
CREATE OR REPLACE VIEW marts.v_fall_klaerung AS
WITH per_az AS MATERIALIZED (
  SELECT aktenzeichen,
         sum(rechnung_brutto)          AS rechnung_brutto,
         sum(rechnung_mwst)            AS rechnung_mwst,
         sum(erste_zahlung)            AS erste_zahlung,
         sum(gezahlt_gesamt)           AS gezahlt_gesamt,
         sum(ausgebucht)               AS ausgebucht,
         bool_and(ist_mwst_einbehalt)  AS mwst_einbehalt,
         min(erste_zahlung_datum)      AS erste_zahlung_datum
  FROM core.fact_rechnung_zahlung
  WHERE aktenzeichen IS NOT NULL AND erste_zahlung IS NOT NULL
  GROUP BY aktenzeichen
),
deal AS MATERIALIZED (
  -- Ein Deal je Aktenzeichen: gewonnen vor offen, dann der jüngste.
  SELECT DISTINCT ON (aktenzeichen)
         aktenzeichen, deal_id, status, won_time, ausgebucht_grund_id, anwalt_org_id
  FROM core.fact_ausbuchung
  WHERE status IN ('won', 'open')
  ORDER BY aktenzeichen, (status = 'won') DESC, add_time DESC
),
art AS MATERIALIZED (
  SELECT deal_id, differenz_art_id, differenz_art FROM core.fact_zahlungsdifferenz_art
),
zweite AS MATERIALIZED (
  SELECT rz.aktenzeichen,
         (array_agg(z.buchungsdatum ORDER BY z.buchungsdatum, z.log_id))[2] AS zweite_zahlung_datum
  FROM core.fact_zahlung z
  JOIN core.fact_rechnung_zahlung rz ON rz.invoice_id = z.invoice_id
  WHERE z.buchungstyp = 'zahlung' AND rz.aktenzeichen IS NOT NULL
  GROUP BY rz.aktenzeichen
),
schreiben AS MATERIALIZED (
  SELECT aktenzeichen,
         count(*)              AS anzahl_schreiben,
         sum(kuerzungsbetrag)  AS schreiben_betrag
  FROM core.fact_kuerzungsereignis
  GROUP BY aktenzeichen
),
basis AS (
  SELECT p.aktenzeichen,
         d.deal_id,
         d.status,
         d.won_time,
         p.rechnung_brutto,
         p.erste_zahlung,
         p.gezahlt_gesamt,
         p.ausgebucht,
         round(p.rechnung_brutto - p.erste_zahlung, 2)                    AS differenz,
         round(p.gezahlt_gesamt - p.erste_zahlung, 2)                     AS nachzahlung,
         round(p.rechnung_brutto - p.gezahlt_gesamt - p.ausgebucht, 2)    AS rest,
         p.erste_zahlung_datum,
         zw.zweite_zahlung_datum,
         d.ausgebucht_grund_id,
         (d.anwalt_org_id IS NOT NULL)                                    AS mit_anwalt,
         a.differenz_art_id,
         a.differenz_art,
         COALESCE(s.anzahl_schreiben, 0)                                  AS anzahl_schreiben,
         s.schreiben_betrag,
         p.mwst_einbehalt
  FROM per_az p
  JOIN deal d           ON d.aktenzeichen = p.aktenzeichen
  LEFT JOIN art a       ON a.deal_id      = d.deal_id
  LEFT JOIN zweite zw   ON zw.aktenzeichen = p.aktenzeichen
  LEFT JOIN schreiben s ON s.aktenzeichen = p.aktenzeichen
  WHERE p.erste_zahlung_datum >= DATE '2024-01-01'
    AND p.rechnung_brutto - p.erste_zahlung > 1
    AND NOT p.mwst_einbehalt
)
SELECT b.*,
       CASE
         WHEN b.differenz_art_id BETWEEN 85 AND 91       THEN 'KUERZUNG'
         WHEN b.differenz_art_id = 92                    THEN 'QUOTE'
         WHEN b.differenz_art_id = 93                    THEN 'TEILZAHLUNG'
         WHEN b.differenz_art_id = 94                    THEN 'KEINE'
         WHEN b.ausgebucht_grund_id = 71                 THEN 'QUOTE'
         WHEN b.anzahl_schreiben > 0                     THEN 'KUERZUNG'
         WHEN b.ausgebucht_grund_id IN (69,70,72,73,74)  THEN 'KUERZUNG'
         ELSE 'UNGEKLAERT'
       END AS art,
       CASE
         WHEN b.differenz_art_id IS NOT NULL             THEN 'pipedrive'
         WHEN b.ausgebucht_grund_id = 71                 THEN 'ausbuchungsgrund'
         WHEN b.anzahl_schreiben > 0                     THEN 'schreiben'
         WHEN b.ausgebucht_grund_id IN (69,70,72,73,74)  THEN 'ausbuchungsgrund'
       END AS beleg
FROM basis b;

-- === Kürzungsschreiben ohne Fall (nur Zählgrößen, keine Schadennummer) ========
-- Nur Schreiben ab 2024 (Datum oder Aktenzeichen-Jahr): die 47 OneDrive-Altschreiben
-- 2019–2022 betreffen Vor-Pipedrive-Fälle und sind kein Zuordnungsfehler.
CREATE OR REPLACE VIEW core.v_kuerzungsschreiben_ohne_fall AS
SELECT k.extracted_at,
       NULLIF(trim(k.payload->>'versicherer'), '')   AS versicherer,
       (NULLIF(k.payload->>'datum', ''))::date       AS datum,
       (k.payload->>'kuerzungsbetrag')::numeric(12,2) AS kuerzungsbetrag
FROM raw.kuerzungsschreiben k
WHERE (k.aktenzeichen IS NULL
       OR NOT EXISTS (SELECT 1 FROM core.fact_durchlauf d WHERE d.aktenzeichen = k.aktenzeichen))
  AND (   (NULLIF(k.payload->>'datum', ''))::date >= DATE '2024-01-01'
       OR CASE WHEN k.aktenzeichen ~ '^\d{4}/' THEN substring(k.aktenzeichen FROM 3 FOR 2)::int >= 24 ELSE false END
       OR (k.aktenzeichen IS NULL AND NULLIF(k.payload->>'datum', '') IS NULL));

-- === Prüfregeln: jede Zeile ist ein Befund ====================================
-- schwere: fehler (Zahl ist falsch) · warnung (Zahl ist fraglich) · hinweis (prüfen)
CREATE OR REPLACE VIEW marts.v_qualitaet_befunde AS
WITH rz AS MATERIALIZED (
  SELECT aktenzeichen,
         sum(rechnung_brutto) AS rechnung_brutto,
         sum(gezahlt_gesamt)  AS gezahlt_gesamt,
         sum(ausgebucht)      AS ausgebucht,
         bool_or(erste_zahlung IS NOT NULL) AS hat_zahlung
  FROM core.fact_rechnung_zahlung
  WHERE aktenzeichen IS NOT NULL
  GROUP BY aktenzeichen
),
won AS MATERIALIZED (
  SELECT DISTINCT ON (aktenzeichen)
         aktenzeichen, deal_id, won_time, deal_value_brutto, ausgebucht_betrag, ausgebucht_grund_id
  FROM core.fact_ausbuchung
  WHERE status = 'won' AND won_time >= TIMESTAMPTZ '2024-01-01'
  ORDER BY aktenzeichen, won_time DESC
),
art AS MATERIALIZED (
  SELECT deal_id, differenz_art_id, differenz_art FROM core.fact_zahlungsdifferenz_art
),
kl AS MATERIALIZED (
  SELECT aktenzeichen, differenz, schreiben_betrag, art, erste_zahlung_datum
  FROM marts.v_fall_klaerung
),
w AS (
  SELECT w.*, r.rechnung_brutto, r.gezahlt_gesamt, r.ausgebucht, r.hat_zahlung,
         a.differenz_art_id, a.differenz_art
  FROM won w
  LEFT JOIN rz  r ON r.aktenzeichen = w.aktenzeichen
  LEFT JOIN art a ON a.deal_id      = w.deal_id
)
SELECT 'Q01' AS regel, 'warnung' AS schwere, 'Rechnungsbetrag ≠ Deal-Wert' AS titel,
       aktenzeichen, deal_id, round(rechnung_brutto - deal_value_brutto, 2) AS betrag,
       'sevDesk ' || rechnung_brutto || ' € / Pipedrive ' || deal_value_brutto || ' €' AS detail
FROM w
WHERE rechnung_brutto IS NOT NULL AND deal_value_brutto IS NOT NULL
  AND abs(rechnung_brutto - deal_value_brutto) > 1
UNION ALL
SELECT 'Q02', 'fehler', 'Ausbuchung Pipedrive ≠ sevDesk',
       aktenzeichen, deal_id, round(COALESCE(ausgebucht_betrag, 0) - ausgebucht, 2),
       'Pipedrive ' || COALESCE(ausgebucht_betrag::text, 'leer') || ' € / sevDesk ' || ausgebucht || ' €'
FROM w
WHERE rechnung_brutto IS NOT NULL
  AND abs(COALESCE(ausgebucht_betrag, 0) - ausgebucht) > 1
UNION ALL
SELECT 'Q03', 'fehler', 'Abgeschlossen ohne Rechnung in sevDesk',
       aktenzeichen, deal_id, deal_value_brutto,
       'kein sevDesk-Beleg mit diesem Aktenzeichen'
FROM w
WHERE rechnung_brutto IS NULL
UNION ALL
SELECT 'Q04', 'warnung', 'Abgeschlossen ohne Zahlung und Ausbuchung',
       aktenzeichen, deal_id, rechnung_brutto,
       'Rechnung vorhanden, aber keine Buchung'
FROM w
WHERE rechnung_brutto IS NOT NULL AND NOT hat_zahlung AND ausgebucht = 0
UNION ALL
SELECT 'Q05', 'warnung', 'Mehr bezahlt als berechnet',
       aktenzeichen, deal_id, round(gezahlt_gesamt + ausgebucht - rechnung_brutto, 2),
       'Zahlungen + Ausbuchung übersteigen die Rechnung'
FROM w
WHERE rechnung_brutto IS NOT NULL AND gezahlt_gesamt + ausgebucht - rechnung_brutto > 1
UNION ALL
SELECT 'Q06', 'fehler', 'Abgeschlossen mit offenem Rest',
       aktenzeichen, deal_id, round(rechnung_brutto - gezahlt_gesamt - ausgebucht, 2),
       'weder bezahlt noch ausgebucht'
FROM w
WHERE rechnung_brutto IS NOT NULL AND hat_zahlung
  AND rechnung_brutto - gezahlt_gesamt - ausgebucht > 1
UNION ALL
SELECT 'Q07', 'warnung', 'Ausbuchung ohne Grund',
       aktenzeichen, deal_id, ausgebucht,
       'weder Ausbuchungsgrund noch Zahlungsdifferenz gesetzt'
FROM w
WHERE ausgebucht > 0.01 AND ausgebucht_grund_id IS NULL AND differenz_art_id IS NULL
UNION ALL
SELECT 'Q08', 'warnung', 'Klassifizierung widerspricht Ausbuchung',
       aktenzeichen, deal_id, ausgebucht,
       '„' || differenz_art || '", aber ' || ausgebucht || ' € ausgebucht'
FROM w
WHERE differenz_art_id IN (93, 94) AND ausgebucht > 0.01
UNION ALL
SELECT 'Q09', 'hinweis', 'Zahlungsdifferenz gesetzt, aber keine Differenz',
       w.aktenzeichen, w.deal_id, NULL::numeric,
       '„' || w.differenz_art || '" ohne Differenz zur ersten Zahlung'
FROM w
WHERE w.differenz_art_id IS NOT NULL AND w.rechnung_brutto IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM kl WHERE kl.aktenzeichen = w.aktenzeichen)
UNION ALL
SELECT 'Q10', 'hinweis', 'Betrag im Schreiben ≠ Zahlungsdifferenz',
       kl.aktenzeichen, NULL::bigint, round(kl.schreiben_betrag - kl.differenz, 2),
       'Schreiben ' || kl.schreiben_betrag || ' € / Differenz ' || kl.differenz || ' €'
FROM kl
WHERE kl.schreiben_betrag IS NOT NULL
  AND abs(kl.schreiben_betrag - kl.differenz) > greatest(5, 0.05 * kl.differenz)
UNION ALL
SELECT 'Q11', 'hinweis', 'Kürzungsschreiben ohne Fall',
       NULL::text, NULL::bigint, k.kuerzungsbetrag,
       COALESCE(k.versicherer, 'Versicherer unbekannt') || COALESCE(', Schreiben vom ' || to_char(k.datum, 'DD.MM.YYYY'), '')
FROM core.v_kuerzungsschreiben_ohne_fall k
UNION ALL
SELECT 'Q12', 'warnung', 'Mehrere Deals mit demselben Aktenzeichen',
       d.aktenzeichen, min(d.deal_id), NULL::numeric,
       count(*) || ' Deals'
FROM core.fact_durchlauf d
WHERE d.add_time >= TIMESTAMPTZ '2024-01-01'
GROUP BY d.aktenzeichen
HAVING count(*) > 1;
