// ============================================================================
//  WAQQTI — Edge Function : formations-notify
//  Messages automatiques des inscriptions aux FORMATIONS (sessions).
//
//  Deux façons de l'appeler :
//   1) Database Webhook sur la table `formations_inscriptions` (INSERT + UPDATE),
//      en-tête x-webhook-secret = WEBHOOK_SECRET (le même que whatsapp-notify).
//        • INSERT  sans acompte → « place confirmée » à la cliente
//                  avec acompte → demande d'acompte (pas de « confirmé »)
//                  + « nouvelle inscription » à la gérante
//        • UPDATE  reçu déposé            → gérante « reçu à vérifier »
//                  acompte validé         → « place confirmée » à la cliente
//                  reçu refusé            → nouvelle demande d'acompte
//                  inscription annulée    → e-mail à la cliente (session annulée
//                                           ou place annulée par le salon)
//   2) Tâche planifiée (Supabase → Integrations → Cron), une fois par jour,
//      en-tête x-cron-secret = CRON_SECRET (le même que rappels-rdv) :
//        • rappel la veille du 1ᵉʳ jour de formation.
//
//  AUCUN nouveau modèle Meta à faire approuver : on réutilise ceux des RDV
//  (waqqti_confirmation, waqqti_demande_acompte, waqqti_acompte_valide,
//   waqqti_nouveau_rdv, rappel_rdv). La « prestation » devient
//  « Formation : <titre> » et la date devient « du … au …, 9h00–16h00 ».
//  Il n'existe pas de modèle WhatsApp d'annulation : l'annulation part par
//  e-mail, et le dashboard propose un message WhatsApp en un clic.
//
//  Quota de la formule respecté (cf. _shared/notifications.ts).
//  Chaque message n'est envoyé qu'une fois (table formations_notifications).
// ============================================================================

import {
  admin, toWa, fmtDA, esc, mailHtml, notifier, emailClient, emailGerant, SITE,
} from "../_shared/notifications.ts";

const WEBHOOK_SECRET = Deno.env.get("WEBHOOK_SECRET") ?? "";
const CRON_SECRET = Deno.env.get("CRON_SECRET") ?? "";

// ── Formats ─────────────────────────────────────────────────────────────────
function jourFr(ymd: string): string {
  // midi UTC : pas de décalage de jour quel que soit le fuseau
  return new Date(ymd + "T12:00:00Z").toLocaleDateString("fr-FR", {
    weekday: "short", day: "numeric", month: "long", timeZone: "UTC",
  });
}
function heure(h: string): string {
  const [hh, mm] = String(h ?? "").split(":");
  return `${Number(hh)}h${mm ?? "00"}`;
}
function ajouterJours(ymd: string, n: number): string {
  const d = new Date(ymd + "T12:00:00Z");
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}
// « du sam. 12 janvier au lun. 14 janvier, 9h00–16h00 » ou « le sam. 12 janvier, 9h00–16h00 »
function quandSession(s: any): string {
  const fin = ajouterJours(s.date_debut, (s.nb_jours || 1) - 1);
  const dates = (s.nb_jours || 1) > 1
    ? `du ${jourFr(s.date_debut)} au ${jourFr(fin)}`
    : `le ${jourFr(s.date_debut)}`;
  return `${dates}, ${heure(s.heure_debut)}–${heure(s.heure_fin)}`;
}
const nomFormation = (s: any) => `Formation : ${s.titre}`;

function ribLine(s: any): string {
  const t = s.rib_type === "baridimob" ? "BaridiMob"
    : s.rib_type === "ccp" ? "CCP"
    : s.rib_type === "rib" ? "RIB" : "Paiement";
  const cle = s.rib_cle ? " clé " + s.rib_cle : "";
  const tit = s.rib_titulaire ? ` (${s.rib_titulaire})` : "";
  return `${t} ${s.rib_numero ?? ""}${cle}${tit}`.trim();
}

async function premierEnvoi(inscriptionId: string, evenement: string): Promise<boolean> {
  const { error } = await admin
    .from("formations_notifications")
    .insert({ inscription_id: inscriptionId, evenement });
  if (!error) return true;
  if (error.code === "23505") return false;
  console.error("formations_notifications", error.message);
  return true;
}

// ── E-mails ─────────────────────────────────────────────────────────────────
const lienSalon = (salon: any) => `${SITE}/salon/${encodeURIComponent(salon.slug ?? "")}`;

function mailPlaceConfirmee(r: any, salon: any, s: any) {
  return {
    subject: `Place confirmée — ${s.titre}`,
    html: mailHtml("Votre place est confirmée", [
      `Bonjour ${esc(r.client_nom ?? "")},`,
      `Votre inscription à <b>${esc(s.titre)}</b> chez <b>${esc(salon.nom)}</b> est confirmée :`,
      `<b style="font-size:16px">${esc(quandSession(s))}</b>`,
      salon.adresse ? `📍 ${esc(salon.adresse)}` : "",
    ].filter(Boolean)),
  };
}
function mailDemandeAcompte(r: any, salon: any, s: any) {
  return {
    subject: `Acompte à régler — ${s.titre}`,
    html: mailHtml("Réservez votre place avec l'acompte", [
      `Bonjour ${esc(r.client_nom ?? "")},`,
      `Votre place à <b>${esc(s.titre)}</b> (${esc(quandSession(s))}) chez <b>${esc(salon.nom)}</b> est réservée en attendant l'acompte de <b>${esc(fmtDA(r.acompte_montant))}</b>.`,
      `Paiement : <b>${esc(ribLine(salon))}</b>`,
      `Envoyez ensuite la photo du reçu depuis la page du salon : <a href="${lienSalon(salon)}" style="color:#D26F1A">${esc(salon.nom)}</a>.`,
      `Sans reçu avant l'échéance, la place est libérée automatiquement.`,
    ]),
  };
}
function mailAnnulation(r: any, salon: any, s: any) {
  const sessionAnnulee = s.statut === "annulee";
  return {
    subject: `${sessionAnnulee ? "Session annulée" : "Inscription annulée"} — ${s.titre}`,
    html: mailHtml(sessionAnnulee ? "La session est annulée" : "Votre inscription est annulée", [
      `Bonjour ${esc(r.client_nom ?? "")},`,
      sessionAnnulee
        ? `<b>${esc(salon.nom)}</b> a annulé la session <b>${esc(s.titre)}</b> prévue ${esc(quandSession(s))}.`
        : `Votre inscription à <b>${esc(s.titre)}</b> (${esc(quandSession(s))}) chez <b>${esc(salon.nom)}</b> est annulée.`,
      `Pour toute question (acompte, autre date), contactez le salon${salon.telephone ? " au <b>" + esc(salon.telephone) + "</b>" : ""}.`,
    ]),
  };
}
function mailGerant(titre: string, r: any, s: any) {
  return {
    subject: `Waqqti — ${titre}`,
    html: mailHtml(titre, [
      `<b>${esc(s.titre)}</b> · ${esc(quandSession(s))}`,
      `Cliente : <b>${esc(r.client_nom ?? "")}</b> · ${esc(r.client_telephone ?? "—")}`,
      `<a href="${SITE}/pro/dashboard" style="color:#D26F1A">Ouvrir mon espace pro</a>`,
    ]),
  };
}

// ── Webhook (inscriptions) ──────────────────────────────────────────────────
async function webhook(payload: any): Promise<void> {
  const type = payload.type;
  const row = payload.record;
  const old = payload.old_record;
  if (!row || !row.session_id) return;

  const { data: s } = await admin.from("formations_sessions").select("*").eq("id", row.session_id).single();
  if (!s) return;
  const { data: salon } = await admin.from("salons").select("*").eq("id", row.salon_id).single();
  if (!salon) return;

  const clientWa = toWa(row.client_telephone);
  const gerantWa = toWa(salon.telephone);
  const clientMail = await emailClient(row);
  const gerantMail = await emailGerant(salon);
  const quand = quandSession(s);
  const acompteDu = (r: any) => !!r && (r.acompte_statut === "en_attente" || r.acompte_statut === "refuse")
    && Number(r.acompte_montant || 0) > 0;

  const placeConfirmee = () => notifier({
    salon,
    wa: { to: clientWa, template: "waqqti_confirmation",
          params: [row.client_nom ?? "cliente", salon.nom, nomFormation(s), quand] },
    mail: { to: clientMail, ...mailPlaceConfirmee(row, salon, s) },
  });
  const demandeAcompte = () => notifier({
    salon,
    wa: { to: clientWa, template: "waqqti_demande_acompte",
          params: [salon.nom, fmtDA(row.acompte_montant), ribLine(salon)] },
    mail: { to: clientMail, ...mailDemandeAcompte(row, salon, s) },
  });
  const alerteGerant = (titre: string) => notifier({
    salon,
    wa: { to: gerantWa, template: "waqqti_nouveau_rdv",
          params: [titre + " · " + s.titre, row.client_nom ?? "cliente", row.client_telephone ?? "—", quand] },
    mail: { to: gerantMail, ...mailGerant(titre, row, s) },
  });

  if (type === "INSERT") {
    if (row.statut === "annulee") return;
    if (clientWa || clientMail) {
      if (acompteDu(row)) {
        if (await premierEnvoi(row.id, "demande_acompte")) await demandeAcompte();
      } else if (await premierEnvoi(row.id, "confirmation")) {
        await placeConfirmee();
      }
    }
    if ((gerantWa || gerantMail) && await premierEnvoi(row.id, "nouvelle_inscription")) {
      await alerteGerant("Nouvelle inscription formation");
    }
    return;
  }

  if (type !== "UPDATE" || !old) return;

  // Annulation (session annulée, place annulée par le salon, acompte expiré)
  if (row.statut === "annulee") {
    if (old.statut !== "annulee" && clientMail && await premierEnvoi(row.id, "annulation")) {
      await notifier({ salon, wa: null, mail: { to: clientMail, ...mailAnnulation(row, salon, s) } });
    }
    return;
  }

  const nouveauJustif = !!row.justificatif_url && row.acompte_statut === "en_attente" &&
    (row.justificatif_url !== old.justificatif_url || old.acompte_statut === "refuse");
  if (nouveauJustif && (gerantWa || gerantMail)
      && await premierEnvoi(row.id, "justif:" + (row.acompte_deadline ?? ""))) {
    await alerteGerant("Reçu d'acompte à vérifier");
  }

  if (row.acompte_statut !== old.acompte_statut) {
    if (row.acompte_statut === "recu" && (clientWa || clientMail)
        && await premierEnvoi(row.id, "acompte_valide")) {
      await notifier({
        salon,
        wa: { to: clientWa, template: "waqqti_acompte_valide", params: [salon.nom, quand] },
        mail: { to: clientMail, ...mailPlaceConfirmee(row, salon, s) },
      });
    }
    if (row.acompte_statut === "refuse" && (clientWa || clientMail) && old.justificatif_url
        && await premierEnvoi(row.id, "refus:" + (row.acompte_deadline ?? ""))) {
      await demandeAcompte();
    }
  }
}

// ── Rappel la veille du 1ᵉʳ jour ────────────────────────────────────────────
async function rappels(): Promise<Record<string, number>> {
  // « Demain » en heure d'Algérie
  const demain = new Date(Date.now() + 24 * 3600 * 1000)
    .toLocaleDateString("en-CA", { timeZone: "Africa/Algiers" });

  const { data: sessions, error } = await admin
    .from("formations_sessions")
    .select("*, salons(id, nom, owner, adresse, slug, telephone)")
    .eq("statut", "ouverte")
    .eq("date_debut", demain);
  if (error) throw new Error(error.message);

  const compte = { whatsapp: 0, email: 0, aucun: 0, candidates: 0 };
  for (const s of sessions ?? []) {
    const salon = Array.isArray(s.salons) ? s.salons[0] : s.salons;
    if (!salon) continue;
    const { data: inscrites } = await admin
      .from("formations_inscriptions")
      .select("*")
      .eq("session_id", s.id)
      .eq("statut", "confirmee")
      .eq("rappel_envoye", false);
    for (const r of inscrites ?? []) {
      compte.candidates++;
      const wa = toWa(r.client_telephone);
      const mail = await emailClient(r);
      if (wa || mail) {
        const canal = await notifier({
          salon,
          wa: wa ? { to: wa, template: "rappel_rdv", params: [salon.nom ?? "votre salon", quandSession(s)] } : null,
          mail: {
            to: mail,
            subject: `Rappel : ${s.titre} commence demain`,
            html: mailHtml("Votre formation commence demain", [
              `Bonjour ${esc(r.client_nom ?? "")},`,
              `Rappel : <b>${esc(s.titre)}</b> chez <b>${esc(salon.nom ?? "")}</b>`,
              `<b style="font-size:16px">${esc(quandSession(s))}</b>`,
              salon.adresse ? `📍 ${esc(salon.adresse)}` : "",
              `En cas d'empêchement, merci de prévenir le salon.`,
            ].filter(Boolean)),
          },
        });
        compte[canal]++;
      }
      await admin.from("formations_inscriptions").update({ rappel_envoye: true }).eq("id", r.id);
    }
  }
  return compte;
}

Deno.serve(async (req) => {
  const viaCron = !!req.headers.get("x-cron-secret");
  if (viaCron) {
    if (!CRON_SECRET) {
      console.error("❌ CRON_SECRET manquant : appel refusé.");
      return new Response("server misconfigured", { status: 500 });
    }
    if (req.headers.get("x-cron-secret") !== CRON_SECRET) {
      return new Response("unauthorized", { status: 401 });
    }
    try {
      const r = await rappels();
      return new Response(JSON.stringify(r), { status: 200, headers: { "content-type": "application/json" } });
    } catch (e) {
      console.error(e);
      return new Response("error", { status: 500 });
    }
  }

  if (!WEBHOOK_SECRET) {
    console.error("❌ WEBHOOK_SECRET manquant : appel refusé.");
    return new Response("server misconfigured", { status: 500 });
  }
  if (req.headers.get("x-webhook-secret") !== WEBHOOK_SECRET) {
    return new Response("unauthorized", { status: 401 });
  }
  let payload: any;
  try { payload = await req.json(); } catch { return new Response("bad json", { status: 400 }); }
  try { await webhook(payload); } catch (e) { console.error(e); }
  return new Response("ok", { status: 200, headers: { "content-type": "text/plain" } });
});
