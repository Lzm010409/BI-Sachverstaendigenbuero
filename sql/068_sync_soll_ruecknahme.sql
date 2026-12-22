-- 068_sync_soll_ruecknahme.sql
-- Sync-System 12/2026, Phase 3 (Nachtabgleich sevDesk → Pipedrive).
--
-- marts.v_sync_pipedrive_soll aus 067 setzt ausg_soll nur
--   - auf die Ausbuchung laut sevDesk (Konto 1203), wenn > 0, oder
--   - auf 0, wenn der Deal gewonnen und voll bezahlt ist.
-- Eine in sevDesk zurückgenommene Ausbuchung bei einem noch nicht voll
-- bezahlten Fall ergab NULL (= nicht schreiben); „Ausgebuchter Betrag“ in
-- Pipedrive blieb dann stehen. Führend für das Feld ist sevDesk
-- (Entscheidung Sync-System, Phase 0), deshalb:
--   neu: steht in Pipedrive ein Betrag > 0 und sevDesk hat keine Ausbuchung
--        (mehr), ist das Soll 0.
-- Sonst unverändert. Spalten und Reihenfolge wie 067.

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
            WHEN COALESCE(d.ausgebucht_betrag, 0) > 0 AND re.ausgebucht = 0 THEN 0
            WHEN d.status = 'won' AND re.rechnung - re.gezahlt <= 0.05 THEN 0
            ELSE NULL END  AS ausg_soll,
       round(re.rechnung - re.gezahlt - re.ausgebucht, 2) AS offen
FROM core.v_fall_deal d
JOIN re ON re.aktenzeichen = d.aktenzeichen;

GRANT SELECT ON marts.v_sync_pipedrive_soll TO metabase_ro;
