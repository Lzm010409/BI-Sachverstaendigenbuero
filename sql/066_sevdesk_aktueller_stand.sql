-- 066_sevdesk_aktueller_stand.sql — Warehouse rechnet nur mit dem aktuellen sevDesk-Stand
--
-- Befund 21.12.2026 (Rückfrage Luke zu 0826/2071TG): raw.sevdesk_* behält Zeilen, die
-- sevDesk gar nicht mehr liefert („Rohdaten heilig“, Upsert ohne Löschen). core hat sie
-- bisher mitgezählt:
--   1. Gelöschte Rechnungen: z. B. 0826/2071TG01 (1.760,73 €) am 07.10. durch TG02
--      ersetzt und gelöscht – zählte weiter als offene Forderung (Q01, Q06).
--   2. Entwürfe (Status 100): 8 Stück, alle in sevDesk nicht mehr vorhanden.
--   3. Stornierte Rechnungen: Status 1000, nichts gezahlt, keine Buchung und eine
--      Stornorechnung (SR) über den Gegenbetrag. Die SR trägt kein Aktenzeichen
--      („extern…“), deshalb blieb die stornierte RE als offene Forderung stehen (7 Fälle).
--   4. Gelöschte oder umgebuchte Zahlungs-/Ausbuchungsbuchungen: 18 Buchungen, die
--      sevDesk nicht mehr liefert (z. B. zurückgenommene Ausbuchungen auf Konto 1203,
--      doppelt gebuchte Zahlungen) – erzeugten „mehr bezahlt als berechnet“ (Q05).
--      Ursache: sevDesk vergibt bei jeder Umbuchung neue log_ids für dieselbe
--      Banktransaktion (z. B. 0826/2043TG: 1.314,30 € unter drei log_ids); der Upsert
--      auf log_id hängt sie an. Rückzahlungen kommen als negativer Betrag und werden
--      mit dem aktuellen Stand korrekt saldiert (+209,85 / −209,85).
-- Regel „aktuell“: im letzten erfolgreichen Lauf des jeweiligen Extraktors gesehen
-- (extracted_at ≥ raw._sync_state.last_run − 6 h; ein Lauf dauert Minuten). Ohne
-- Lauf-Stand bleibt alles erhalten. raw bleibt unverändert.
--
-- Prüfregeln: Q01 nennt die Zahl der Rechnungen; Q03 unterscheidet Fälle vor dem
-- Ladezeitraum (SEVDESK_SINCE) und Deal-Wert 0 (Hinweis) von echten Lücken (Fehler);
-- neu Q16 listet, was nicht gezählt wird.

-- === Status jeder sevDesk-Rechnung ==============================================
CREATE OR REPLACE VIEW core.v_sevdesk_rechnung AS
WITH lauf AS (
  SELECT (SELECT last_run FROM raw._sync_state WHERE source = 'sevdesk_invoices') AS last_run
),
inv AS (
  SELECT i.id,
         i.extracted_at,
         i.payload->>'invoiceNumber'                                  AS rechnungsnummer,
         substring(upper(regexp_replace(i.payload->>'invoiceNumber', '\s', '', 'g')) FROM '\d{4}/\d+TG') AS aktenzeichen,
         i.payload->>'status'                                         AS status,
         i.payload->>'invoiceType'                                    AS typ,
         (i.payload->>'sumGross')::numeric(12,2)                      AS brutto,
         COALESCE((i.payload->>'paidAmount')::numeric(12,2), 0)       AS bezahlt_laut_sevdesk
  FROM raw.sevdesk_invoices i
),
merkmale AS (
  SELECT inv.*,
         (lauf.last_run IS NULL OR inv.extracted_at >= lauf.last_run - interval '6 hours') AS in_sevdesk,
         inv.status = '100' AS entwurf,
         (inv.typ = 'RE' AND inv.status = '1000' AND inv.bezahlt_laut_sevdesk = 0
          AND NOT EXISTS (SELECT 1 FROM raw.sevdesk_invoice_bookings b WHERE b.invoice_id = inv.id)
          AND EXISTS (SELECT 1 FROM inv sr WHERE sr.typ = 'SR' AND sr.brutto = -inv.brutto)) AS storniert
  FROM inv CROSS JOIN lauf
)
SELECT id AS invoice_id, rechnungsnummer, aktenzeichen, status, typ, brutto, bezahlt_laut_sevdesk,
       in_sevdesk, entwurf, storniert,
       (typ = 'RE' AND in_sevdesk AND NOT entwurf AND NOT storniert) AS zaehlt,
       CASE WHEN NOT in_sevdesk THEN 'in sevDesk gelöscht'
            WHEN entwurf        THEN 'Entwurf'
            WHEN storniert      THEN 'storniert'
            WHEN typ <> 'RE'    THEN 'Stornorechnung'
       END AS grund
FROM merkmale;

-- === Buchungen: nur was sevDesk im letzten Lauf noch geliefert hat ===============
CREATE OR REPLACE VIEW core.fact_zahlung AS
SELECT
  (b.payload->>'log_id')::bigint            AS log_id,
  b.invoice_id,
  (b.payload->>'amount')::numeric(12,2)     AS betrag,
  (b.payload->>'booking_date')::timestamptz AS buchungsdatum,
  b.payload->>'konto_name'                  AS konto_name,
  b.payload->>'konto_nr'                    AS konto_nr,
  CASE
    WHEN b.payload->>'konto_name' ILIKE '%ausgebuch%' OR b.payload->>'konto_nr' = '1203'
      THEN 'ausbuchung'
    ELSE 'zahlung'
  END                                       AS buchungstyp
FROM raw.sevdesk_invoice_bookings b
WHERE b.extracted_at >= COALESCE(
        (SELECT last_run FROM raw._sync_state WHERE source = 'sevdesk_invoice_bookings') - interval '6 hours',
        '-infinity'::timestamptz);

-- === Rechnung + Zahlung: nur gezählte Rechnungen ===================================
CREATE OR REPLACE VIEW core.fact_rechnung_zahlung AS
WITH inv AS (
  SELECT
    r.invoice_id,
    r.brutto                                                    AS rechnung_brutto,
    (i.payload->>'sumTax')::numeric(12,2)                       AS rechnung_mwst,
    r.aktenzeichen
  FROM core.v_sevdesk_rechnung r
  JOIN raw.sevdesk_invoices i ON i.id = r.invoice_id
  WHERE r.zaehlt
),
zahl AS (
  SELECT invoice_id,
         sum(betrag)                                              AS gezahlt_gesamt,
         (array_agg(betrag ORDER BY buchungsdatum, log_id))[1]    AS erste_zahlung,
         min(buchungsdatum)                                       AS erste_zahlung_datum
  FROM core.fact_zahlung WHERE buchungstyp = 'zahlung' GROUP BY invoice_id
),
ausb AS (
  SELECT invoice_id, sum(betrag) AS ausgebucht
  FROM core.fact_zahlung WHERE buchungstyp = 'ausbuchung' GROUP BY invoice_id
)
SELECT
  inv.invoice_id,
  inv.aktenzeichen,
  inv.rechnung_brutto,
  inv.rechnung_mwst,
  COALESCE(zahl.gezahlt_gesamt, 0)                    AS gezahlt_gesamt,
  zahl.erste_zahlung,
  zahl.erste_zahlung_datum,
  COALESCE(ausb.ausgebucht, 0)                        AS ausgebucht,
  round(inv.rechnung_brutto - zahl.erste_zahlung, 2)  AS kuerzung,
  (zahl.erste_zahlung IS NOT NULL
     AND abs((inv.rechnung_brutto - zahl.erste_zahlung) - inv.rechnung_mwst) <= 0.05) AS ist_mwst_einbehalt
FROM inv
LEFT JOIN zahl ON zahl.invoice_id = inv.invoice_id
LEFT JOIN ausb ON ausb.invoice_id = inv.invoice_id;

-- === Prüfregeln (wie 065, Q01/Q03 präziser, neu Q16) ===============================
CREATE OR REPLACE VIEW marts.v_qualitaet_befunde AS
WITH rz AS MATERIALIZED (
  SELECT aktenzeichen,
         sum(rechnung_brutto) AS rechnung_brutto,
         sum(gezahlt_gesamt)  AS gezahlt_gesamt,
         sum(ausgebucht)      AS ausgebucht,
         bool_or(erste_zahlung IS NOT NULL) AS hat_zahlung,
         min(erste_zahlung_datum) AS erste_zahlung_datum,
         round(sum(CASE WHEN ist_mwst_einbehalt OR erste_zahlung IS NULL THEN 0 ELSE rechnung_brutto - erste_zahlung END), 2) AS differenz,
         count(*) AS anzahl_rechnungen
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
         r.differenz, r.erste_zahlung_datum, r.anzahl_rechnungen
  FROM won w
  LEFT JOIN rz r ON r.aktenzeichen = w.aktenzeichen
)
SELECT 'Q01' AS regel, 'warnung' AS schwere, 'Rechnungsbetrag ≠ Deal-Wert' AS titel,
       aktenzeichen, deal_id, round(rechnung_brutto - deal_value_brutto, 2) AS betrag,
       'sevDesk ' || rechnung_brutto || ' €'
         || CASE WHEN anzahl_rechnungen > 1 THEN ' (' || anzahl_rechnungen || ' Rechnungen)' ELSE '' END
         || ' / Pipedrive ' || deal_value_brutto || ' €' AS detail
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
SELECT 'Q03',
       CASE WHEN COALESCE(deal_value_brutto, 0) = 0 THEN 'hinweis'
            WHEN substring(aktenzeichen FROM 3 FOR 2)::int < 24 THEN 'hinweis'
            ELSE 'fehler' END,
       'Abgeschlossen ohne Rechnung in sevDesk',
       aktenzeichen, deal_id, deal_value_brutto,
       CASE WHEN COALESCE(deal_value_brutto, 0) = 0 THEN 'Deal-Wert 0 – keine Rechnung erwartet?'
            WHEN substring(aktenzeichen FROM 3 FOR 2)::int < 24 THEN 'Fall von 20' || substring(aktenzeichen FROM 3 FOR 2) || ': Rechnung liegt vor dem Ladezeitraum (SEVDESK_SINCE)'
            ELSE 'kein sevDesk-Beleg mit diesem Aktenzeichen (Rechnungsnummer prüfen)' END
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
   OR (differenz_art_id = 92 AND ausgebucht_grund_id IN (69, 70, 72, 73, 74))
UNION ALL
SELECT 'Q16', 'hinweis', 'Rechnung in sevDesk gelöscht, storniert oder Entwurf – nicht gezählt',
       r.aktenzeichen, NULL::bigint, r.brutto,
       r.rechnungsnummer || ': ' || r.grund
FROM core.v_sevdesk_rechnung r
WHERE NOT r.zaehlt AND r.aktenzeichen IS NOT NULL AND r.typ = 'RE';
