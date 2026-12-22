/**
 * test-autoixpert-grenze.ts — harte Grenze für autoiXpert-API-Abrufe.
 *
 * Vorgabe Inhaber (22.12.2026): Abrufe über die autoiXpert-API nur für Fälle ab
 * 02/2026 (Aktenzeichen MMJJ/NummerTG mit MMJJ >= 0226). Für ältere Fälle sind
 * keine Gebühren bezahlt; sie dürfen nie abgerufen werden. Ohne DB.
 */
import { darfAutoixpertAbrufen, filtereAbrufbar } from "../etl/autoixpert/grenze.js";

let failed = 0;
function erwarte(name: string, ist: unknown, soll: unknown): void {
  const ok = JSON.stringify(ist) === JSON.stringify(soll);
  if (!ok) failed++;
  console.log(`${ok ? "ok  " : "FAIL"} ${name}: ${JSON.stringify(ist)}${ok ? "" : ` (erwartet ${JSON.stringify(soll)})`}`);
}

// Grenze selbst
erwarte("0226/2001TG (Feb 2026) erlaubt", darfAutoixpertAbrufen("0226/2001TG"), true);
erwarte("0126/1999TG (Jan 2026) gesperrt", darfAutoixpertAbrufen("0126/1999TG"), false);
erwarte("1225/1800TG (Dez 2025) gesperrt", darfAutoixpertAbrufen("1225/1800TG"), false);
erwarte("1226/2207TG (Dez 2026) erlaubt", darfAutoixpertAbrufen("1226/2207TG"), true);
erwarte("0127/3000TG (Jan 2027) erlaubt", darfAutoixpertAbrufen("0127/3000TG"), true);
erwarte("0324/1130TG (2024) gesperrt", darfAutoixpertAbrufen("0324/1130TG"), false);
// Normalisierung wie im Warehouse
erwarte("Kleinschreibung/Leerzeichen", darfAutoixpertAbrufen(" 0326/2050tg "), true);
// Ungültig → gesperrt (lieber kein Abruf als ein falscher)
erwarte("null gesperrt", darfAutoixpertAbrufen(null), false);
erwarte("leer gesperrt", darfAutoixpertAbrufen(""), false);
erwarte("ohne TG gesperrt", darfAutoixpertAbrufen("0326/2050"), false);
erwarte("Monat 13 gesperrt", darfAutoixpertAbrufen("1326/2050TG"), false);
erwarte("Monat 00 gesperrt", darfAutoixpertAbrufen("0026/2050TG"), false);
erwarte("mit Suffix (Rechnungsnummer) gesperrt", darfAutoixpertAbrufen("0326/2050TG01"), false);

// Filter über Listen
erwarte(
  "filtereAbrufbar",
  filtereAbrufbar([
    { aktenzeichen: "0126/1999TG", id: "a" },
    { aktenzeichen: "0226/2001TG", id: "b" },
    { aktenzeichen: null, id: "c" },
  ]).map((x) => x.id),
  ["b"],
);

if (failed > 0) {
  console.error(`${failed} Test(s) fehlgeschlagen.`);
  process.exit(1);
}
console.log("Alle Tests grün.");
