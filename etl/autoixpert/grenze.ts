/**
 * grenze.ts — harte Grenze für Abrufe über die autoiXpert-API.
 *
 * Vorgabe Inhaber (22.12.2026): Jeder Abruf über die autoiXpert-externalApi ist
 * nur für Fälle ab 02/2026 erlaubt. Für diese Fälle sind die Gebühren an
 * autoiXpert bezahlt; für ältere Fälle nicht – sie dürfen NIE abgerufen werden.
 *
 * Maßgeblich ist das Aktenzeichen `MMJJ/NummerTG` (Monat/Jahr des Falls), nicht
 * das Anlagedatum in Pipedrive. Ein Aktenzeichen, das sich nicht sicher lesen
 * lässt, gilt als gesperrt (lieber kein Abruf als ein kostenpflichtiger falscher).
 *
 * Die Grenze ist bewusst NICHT per Umgebungsvariable absenkbar. Eine Variable
 * darf sie höchstens weiter einschränken (siehe GUTACHTEN_MIN_JJ in
 * etl/gutachten/extract-fachwerte.ts).
 */

const AB_JAHR = 2026;
const AB_MONAT = 2;

export function darfAutoixpertAbrufen(aktenzeichen: string | null | undefined): boolean {
  const az = (aktenzeichen ?? "").toUpperCase().replace(/\s/g, "");
  const m = /^(\d{2})(\d{2})\/\d+TG$/.exec(az);
  if (!m) return false;
  const monat = Number(m[1]);
  const jahr = 2000 + Number(m[2]);
  if (monat < 1 || monat > 12) return false;
  return jahr > AB_JAHR || (jahr === AB_JAHR && monat >= AB_MONAT);
}

export function filtereAbrufbar<T extends { aktenzeichen: string | null }>(liste: T[]): T[] {
  return liste.filter((x) => darfAutoixpertAbrufen(x.aktenzeichen));
}
