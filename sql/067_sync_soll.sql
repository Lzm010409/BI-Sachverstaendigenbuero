-- 067_sync_soll.sql — Rechnung→Fall über die Pipedrive-sevDesk-ID; Sollwerte für den Nachtabgleich
--
-- Befund 22.12.2026: Eine sevDesk-Rechnung kann die Nummer eines Nachbarfalls tragen (Tippfehler in
-- der Rechnungsnummer). Der Pipedrive-Deal nennt sie im Feld „Rechnung ID (sevDesk)“ trotzdem richtig.
-- Regel: Nennt genau ein Fall (Deal-Titel = Aktenzeichen) die Rechnungs-ID, gilt dessen Aktenzeichen;
-- sonst wie bisher das Aktenzeichen aus der Rechnungsnummer.
-- Neu: marts.v_sync_pipedrive_soll – Sollwerte je Deal für den Nachtabgleich sevDesk → Pipedrive
-- (Workflow „Nachtabgleich sevDesk → Pipedrive“, Sync-System 12/2026).

-- === 1) Zuordnung über die Pipedrive-sevDesk-ID ================================
CREATE OR REPLACE VIEW core.v_rechnung_fall_override AS
WITH d AS (
  SELECT upper(regexp_replace(p.payload->>'title', '\s', '', 'g')) AS az,
         COALESCE(p.payload->'custom_fields'->>'d8863fcbcb97aeb225a9418261b5508c0410783f',
                  p.payload->>'d8863fcbcb97aeb225a9418261b5508c0410783f') AS sid
  FROM raw.pipedrive_deals p
), ids AS (
  SELECT d.az, m[1]::bigint AS invoice_id
  FROM d, regexp_matches(COALESCE(d.sid, ''), '(\d{6,})', 'g') AS m
)
SELECT invoice_id, min(az) AS aktenzeichen
FROM ids
WHERE az ~ '^\d{4}/\d+TG\Z'
GROUP BY invoice_id
HAVING count(DISTINCT az) = 1;

-- === 2) Status jeder sevDesk-Rechnung (aus 066, Aktenzeichen mit Vorrang der Zuordnung) ===
CREATE OR REPLACE VIEW core.v_sevdesk_rechnung AS
WITH lauf AS (
  SELECT (SELECT last_run FROM raw._sync_state WHERE source = 'sevdesk_invoices') AS last_run
),
inv AS (
  SELECT i.id,
         i.extracted_at,
         i.payload->>'invoiceNumber'                                  AS rechnungsnummer,
         COALESCE(o.aktenzeichen,
                  substring(upper(regexp_replace(i.payload->>'invoiceNumber', '\s', '', 'g')) FROM '\d{4}/\d+TG')) AS aktenzeichen,
         i.payload->>'status'                                         AS status,
         i.payload->>'invoiceType'                                    AS typ,
         (i.payload->>'sumGross')::numeric(12,2)                      AS brutto,
         COALESCE((i.payload->>'paidAmount')::numeric(12,2), 0)       AS bezahlt_laut_sevdesk
  FROM raw.sevdesk_invoices i
  LEFT JOIN core.v_rechnung_fall_override o ON o.invoice_id = i.id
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

-- === 3) Sollwerte je Deal für den Nachtabgleich ==================================
CREATE OR REPLACE VIEW marts.v_sync_pipedrive_soll AS
WITH re AS (
  SELECT f.aktenzeichen,
         round(sum(f.rechnung_brutto), 2)         AS rechnung,
         round(sum(f.gezahlt_gesamt), 2)          AS gezahlt,
         round(sum(COALESCE(f.ausgebucht, 0)), 2) AS ausgebucht
  FROM core.fact_rechnung_zahlung f
  GROUP BY f.aktenzeichen
)
SELECT d.deal_id,
       d.aktenzeichen,
       d.status,
       d.deal_value_brutto AS wert_pipedrive,
       re.rechnung         AS wert_sevdesk,
       d.ausgebucht_betrag AS ausg_pipedrive,
       CASE WHEN re.ausgebucht > 0 THEN re.ausgebucht
            WHEN d.status = 'won' AND re.rechnung - re.gezahlt <= 0.05 THEN 0
            ELSE NULL END  AS ausg_soll,
       round(re.rechnung - re.gezahlt - re.ausgebucht, 2) AS offen
FROM core.v_fall_deal d
JOIN re ON re.aktenzeichen = d.aktenzeichen;

GRANT SELECT ON core.v_rechnung_fall_override, marts.v_sync_pipedrive_soll TO metabase_ro;
