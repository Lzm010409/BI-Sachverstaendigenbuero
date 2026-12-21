-- 065_qualitaet_review.sql — Korrekturen an der Qualitätsschicht (064) nach Review
--
-- Befunde des unabhängigen Reviews vom 21.12.2026, hier behoben:
--  1. MwSt-Einbehalt je Rechnung: Bei mehreren Rechnungen je Aktenzeichen machte
--     bool_and() aus einem Einbehalt auf EINER Rechnung eine Zahlungsdifferenz.
--     Jetzt: Differenz = Summe der Rechnungs-Differenzen OHNE Rechnungen mit
--     MwSt-Einbehalt.
--  2. Haftungsquote aus dem Schreiben zählte in SQL als Kürzung (nur der
--     Kürzungsblick machte nachträglich eine Quote daraus). Jetzt entscheidet SQL:
--     nennt das Schreiben eine Haftungsquote, ist die Art QUOTE.
--     Reihenfolge der Belege: menschliche Angaben vor maschinell gelesenen –
--     Pipedrive „Zahlungsdifferenz“ → Ausbuchungsgrund → Schreiben.
--  3. Drei verschiedene Deal-Auswahlen (View, Kürzungsblick, Prüfregeln). Jetzt
--     EINE: core.v_fall_deal (ein Deal je Aktenzeichen).
--  5. Q09 meldete Fälle ohne Zahlung oder mit Zahlung vor 2024 als „ohne
--     Differenz“. Jetzt positiv geprüft.
--  6. Q02 behandelte „in Pipedrive nie erfasst“ (null) wie 0. Jetzt: Q02 nur bei
--     erfasstem Betrag, neue Regel Q13 für „Ausbuchung nur in sevDesk“.
--  Außerdem: beleg = 'pipedrive' nur bei bekannten Auswahlen (85–94),
--  Schreiben-Betrag als max statt Summe (Dubletten aus Postfach und OneDrive),
--  neue Regeln Q14 (Zahlung ohne Deal) und Q15 (Klärung widerspricht
--  Ausbuchungsgrund).
--
-- 064 bleibt unverändert (Migrationen sind unveränderlich). Die Views aus 064
-- werden hier ersetzt; Spalten ändern sich, daher DROP + CREATE.

DROP VIEW IF EXISTS marts.v_qualitaet_befunde;
DROP VIEW IF EXISTS marts.v_fall_klaerung;

-- === Ein Deal je Aktenzeichen =================================================
-- Gewonnen vor offen vor verloren; bei mehreren der jüngste Abschluss, dann die
-- jüngste Anlage. Gelöschte Deals schließt core.fact_ausbuchung bereits aus.
CREATE OR REPLACE VIEW core.v_fall_deal AS
SELECT DISTINCT ON (fa.aktenzeichen)
       fa.aktenzeichen,
       fa.deal_id,
       fa.status,
       fa.won_time,
       fa.add_time,
       fa.deal_value_brutto,
       fa.ausgebucht_betrag,
       fa.ausgebucht_grund_id,
       fa.anwalt_org_id,
       fa.org_id,
       za.differenz_art_id,
       za.differenz_art
FROM core.fact_ausbuchung fa
LEFT JOIN core.fact_zahlungsdifferenz_art za ON za.deal_id = fa.deal_id
ORDER BY fa.aktenzeichen,
         CASE fa.status WHEN 'won' THEN 0 WHEN 'open' THEN 1 ELSE 2 END,
         fa.won_time DESC NULLS LAST,
         fa.add_time DESC NULLS LAST;

-- === Fall-Klärung ===============================================================
CREATE VIEW marts.v_fall_klaerung AS
WITH per_az AS MATERIALIZED (
  SELECT aktenzeichen,
         sum(rechnung_brutto)          AS rechnung_brutto,
         sum(erste_zahlung)            AS erste_zahlung,
         sum(gezahlt_gesamt)           AS gezahlt_gesamt,
         sum(ausgebucht)               AS ausgebucht,
         -- Differenz je Rechnung, Rechnungen mit MwSt-Einbehalt zählen mit 0.
         round(sum(CASE WHEN ist_mwst_einbehalt THEN 0 ELSE rechnung_brutto - erste_zahlung END), 2) AS differenz,
         bool_or(ist_mwst_einbehalt)   AS mit_mwst_einbehalt,
         min(erste_zahlung_datum)      AS erste_zahlung_datum
  FROM core.fact_rechnung_zahlung
  WHERE aktenzeichen IS NOT NULL AND erste_zahlung IS NOT NULL
  GROUP BY aktenzeichen
),
deal AS MATERIALIZED (
  SELECT * FROM core.v_fall_deal WHERE status IN ('won', 'open')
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
         count(*)                AS anzahl_schreiben,
         max(kuerzungsbetrag)    AS schreiben_betrag,
         -- gleiche Stichwörter wie die Kategorie „Haftungsquote“ im Kürzungsblick
         bool_or(kuerzungsgrund ~* '(haftungsquote|mithaft|teilschuld|\mquote\M|[0-9]+ ?% *haftung)') AS schreiben_quote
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
         p.differenz,
         round(p.gezahlt_gesamt - p.erste_zahlung, 2)                    AS nachzahlung,
         round(p.rechnung_brutto - p.gezahlt_gesamt - p.ausgebucht, 2)   AS rest,
         p.erste_zahlung_datum,
         zw.zweite_zahlung_datum,
         d.ausgebucht_grund_id,
         (d.anwalt_org_id IS NOT NULL)                                   AS mit_anwalt,
         d.differenz_art_id,
         d.differenz_art,
         COALESCE(s.anzahl_schreiben, 0)                                 AS anzahl_schreiben,
         s.schreiben_betrag,
         COALESCE(s.schreiben_quote, false)                              AS schreiben_quote,
         p.mit_mwst_einbehalt
  FROM per_az p
  JOIN deal d           ON d.aktenzeichen  = p.aktenzeichen
  LEFT JOIN zweite zw   ON zw.aktenzeichen = p.aktenzeichen
  LEFT JOIN schreiben s ON s.aktenzeichen  = p.aktenzeichen
  WHERE p.erste_zahlung_datum >= DATE '2024-01-01'
    AND p.differenz > 1
)
SELECT b.*,
       CASE
         WHEN b.differenz_art_id BETWEEN 85 AND 91       THEN 'KUERZUNG'
         WHEN b.differenz_art_id = 92                    THEN 'QUOTE'
         WHEN b.differenz_art_id = 93                    THEN 'TEILZAHLUNG'
         WHEN b.differenz_art_id = 94                    THEN 'KEINE'
         WHEN b.ausgebucht_grund_id = 71                 THEN 'QUOTE'
         WHEN b.ausgebucht_grund_id IN (69,70,72,73,74)  THEN 'KUERZUNG'
         WHEN b.anzahl_schreiben > 0 AND b.schreiben_quote THEN 'QUOTE'
         WHEN b.anzahl_schreiben > 0                     THEN 'KUERZUNG'
         ELSE 'UNGEKLAERT'
       END AS art,
       CASE
         WHEN b.differenz_art_id BETWEEN 85 AND 94       THEN 'pipedrive'
         WHEN b.ausgebucht_grund_id IN (69,70,71,72,73,74) THEN 'ausbuchungsgrund'
         WHEN b.anzahl_schreiben > 0                     THEN 'schreiben'
       END AS beleg
FROM basis b;

-- === Prüfregeln ===================================================================
CREATE VIEW marts.v_qualitaet_befunde AS
WITH rz AS MATERIALIZED (
  SELECT aktenzeichen,
         sum(rechnung_brutto) AS rechnung_brutto,
         sum(gezahlt_gesamt)  AS gezahlt_gesamt,
         sum(ausgebucht)      AS ausgebucht,
         bool_or(erste_zahlung IS NOT NULL) AS hat_zahlung,
         min(erste_zahlung_datum) AS erste_zahlung_datum,
         round(sum(CASE WHEN ist_mwst_einbehalt OR erste_zahlung IS NULL THEN 0 ELSE rechnung_brutto - erste_zahlung END), 2) AS differenz
  FROM core.fact_rechnung_zahlung
  WHERE aktenzeichen IS NOT NULL
  GROUP BY aktenzeichen
),
won AS MATERIALIZED (
  SELECT * FROM core.v_fall_deal
  WHERE status = 'won' AND won_time >= TIMESTAMPTZ '2024-01-01'
),
kl AS MATERIALIZED (
  SELECT aktenzeichen, differenz, schreiben_betrag FROM marts.v_fall_klaerung
),
w AS (
  SELECT w.*, r.rechnung_brutto, r.gezahlt_gesamt, r.ausgebucht, r.hat_zahlung,
         r.differenz, r.erste_zahlung_datum
  FROM won w
  LEFT JOIN rz r ON r.aktenzeichen = w.aktenzeichen
)
SELECT 'Q01' AS regel, 'warnung' AS schwere, 'Rechnungsbetrag ≠ Deal-Wert' AS titel,
       aktenzeichen, deal_id, round(rechnung_brutto - deal_value_brutto, 2) AS betrag,
       'sevDesk ' || rechnung_brutto || ' € / Pipedrive ' || deal_value_brutto || ' €' AS detail
FROM w
WHERE rechnung_brutto IS NOT NULL AND deal_value_brutto IS NOT NULL
  AND abs(rechnung_brutto - deal_value_brutto) > 1
UNION ALL
SELECT 'Q02', 'fehler', 'Ausbuchung Pipedrive ≠ sevDesk',
       aktenzeichen, deal_id, round(ausgebucht_betrag - ausgebucht, 2),
       'Pipedrive ' || ausgebucht_betrag || ' € / sevDesk ' || ausgebucht || ' €'
FROM w
WHERE rechnung_brutto IS NOT NULL AND ausgebucht_betrag IS NOT NULL
  AND abs(ausgebucht_betrag - ausgebucht) > 1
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
       aktenzeichen, deal_id, NULL::numeric,
       '„' || differenz_art || '", erste Zahlung deckt die Rechnung'
FROM w
WHERE differenz_art_id IS NOT NULL AND hat_zahlung AND differenz <= 1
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
HAVING count(*) > 1
UNION ALL
SELECT 'Q13', 'fehler', 'Ausbuchung nur in sevDesk erfasst',
       aktenzeichen, deal_id, ausgebucht,
       '„Ausgebuchter Betrag“ in Pipedrive leer, sevDesk ' || ausgebucht || ' €'
FROM w
WHERE ausgebucht_betrag IS NULL AND ausgebucht > 0.01
UNION ALL
SELECT 'Q14', 'hinweis', 'Zahlung ohne gewonnenen oder offenen Deal',
       r.aktenzeichen, NULL::bigint, r.differenz,
       'Zahlung ab 2024 in sevDesk, Deal fehlt, verloren oder gelöscht'
FROM rz r
WHERE r.hat_zahlung AND r.erste_zahlung_datum >= TIMESTAMPTZ '2024-01-01'
  AND NOT EXISTS (SELECT 1 FROM core.v_fall_deal d WHERE d.aktenzeichen = r.aktenzeichen AND d.status IN ('won', 'open'))
UNION ALL
SELECT 'Q15', 'warnung', 'Klärung widerspricht Ausbuchungsgrund',
       aktenzeichen, deal_id, NULL::numeric,
       '„' || differenz_art || '“ bei Ausbuchungsgrund ' || ausgebucht_grund_id
FROM w
WHERE (differenz_art_id BETWEEN 85 AND 91 AND ausgebucht_grund_id = 71)
   OR (differenz_art_id = 92 AND ausgebucht_grund_id IN (69, 70, 72, 73, 74));
