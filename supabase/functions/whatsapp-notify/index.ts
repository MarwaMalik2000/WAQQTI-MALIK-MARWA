// ============================================================================
//  WAQQTI — Edge Function : whatsapp-notify
//  Envoi automatique de messages WhatsApp via l'API Meta WhatsApp Business Cloud.
//  Déclenchée par un Database Webhook Supabase sur la table `reservations`
//  (INSERT + UPDATE). Le client n'a RIEN à faire : tout part automatiquement.
//
//  Événements couverts :
//    • INSERT  → sans acompte : confirmation de RDV au client
//              → avec acompte : UNIQUEMENT la demande d'acompte (pas de « confirmé »)
//              → notification "nouveau RDV" au gérant (sauf RDV saisi par le salon :
//                source = 'pro' ; et pas de confirmation client pour un RDV déjà passé)
//    • UPDATE  justificatif déposé        → alerte gérant « à vérifier »
//              acompte_statut 'recu'      → acompte validé = RDV confirmé (client)
//              acompte_statut 'refuse'    → redemande d'acompte (si un reçu existait)
//  Chaque message n'est envoyé qu'UNE fois (table notifications_envoyees).
//
//  Quota de la formule (cf. _shared/notifications.ts) :
//    Solo  → 1 500 WhatsApp / mois, puis bascule automatique vers l'E-MAIL
//            (clients/gérant qui ont un e-mail). Alerte gérant à 80 %.
//    Salon → WhatsApp illimité (compté).
//
//  Secrets à définir (Supabase → Edge Functions → Secrets) :
//    WHATSAPP_TOKEN      = token permanent de l'app Meta
//    WHATSAPP_PHONE_ID   = Phone Number ID du numéro WhatsApp Business
//    SUPABASE_URL        = auto-injecté par Supabase
//    SUPABASE_SERVICE_ROLE_KEY = auto-injecté (lecture salon/prix côté serveur)
//    RESEND_API_KEY, MAIL_FROM = e-mails de secours (quota WhatsApp atteint)
//    WEBHOOK_SECRET      = jeton partagé, comparé à l'en-tête x-webhook-secret
//
//  ⚠️ Les modèles (templates) doivent être créés et APPROUVÉS dans Meta.
//     Noms attendus (langue fr) — voir le guide :
//       waqqti_confirmation, waqqti_demande_acompte,
//       waqqti_acompte_valide, waqqti_nouveau_rdv
// ============================================================================

import {
  admin, toWa, fmtDA, fmtDate, esc, mailHtml, notifier, emailClient, emailGerant, SITE,
} from "../_shared/notifications.ts";

const WEBHOOK_SECRET = Deno.env.get("WEBHOOK_SECRET") ?? "";

function ribLine(s: any): string {
  const t = s.rib_type === "baridimob" ? "BaridiMob"
    : s.rib_type === "ccp" ? "CCP"
    : s.rib_type === "rib" ? "RIB" : "Paiement";
  const cle = s.rib_cle ? " clé " + s.rib_cle : "";
  const tit = s.rib_titulaire ? ` (${s.rib_titulaire})` : "";
  return `${t} ${s.rib_numero ?? ""}${cle}${tit}`.trim();
}

// Anti-doublon : réserve l'événement dans notifications_envoyees.
// Renvoie true si c'est le premier envoi (on peut envoyer), false sinon.
// (Webhooks rejoués, double déclenchement INSERT/UPDATE, relances…)
async function premierEnvoi(reservationId: string, evenement: string): Promise<boolean> {
  const { error } = await admin
    .from("notifications_envoyees")
    .insert({ reservation_id: reservationId, evenement });
  if (!error) return true;
  if (error.code === "23505") return false;           // déjà envoyé
  console.error("notifications_envoyees", error.message);
  return true;                                         // table absente : on n'empêche pas l'envoi
}

// ── E-mails de secours (même contenu que les templates WhatsApp) ────────────
const lienSuivi = (r: any) => `${SITE}/salon/${encodeURIComponent(r._slug ?? "")}`;

function mailConfirmation(r: any, salon: any, quand: string) {
  return {
    subject: `RDV confirmé chez ${salon.nom}`,
    html: mailHtml("Votre rendez-vous est confirmé", [
      `Bonjour ${esc(r.client_nom ?? "")},`,
      `Votre rendez-vous chez <b>${esc(salon.nom)}</b>${r.prestation_nom ? " pour <b>" + esc(r.prestation_nom) + "</b>" : ""} est confirmé :`,
      `<b style="font-size:16px">${esc(quand)}</b>`,
      salon.adresse ? `📍 ${esc(salon.adresse)}` : "",
    ].filter(Boolean)),
  };
}

function mailDemandeAcompte(r: any, salon: any, quand: string) {
  return {
    subject: `Acompte à régler — ${salon.nom}`,
    html: mailHtml("Un acompte est demandé pour votre rendez-vous", [
      `Bonjour ${esc(r.client_nom ?? "")},`,
      `Pour garantir votre rendez-vous du <b>${esc(quand)}</b> chez <b>${esc(salon.nom)}</b>, le salon demande un acompte de <b>${esc(fmtDA(r.acompte_montant))}</b>.`,
      `Paiement : <b>${esc(ribLine(salon))}</b>`,
      salon.rib_instructions ? esc(salon.rib_instructions) : "",
      `Après le versement, envoyez la photo du reçu depuis la page de réservation : <a href="${lienSuivi(r)}" style="color:#D26F1A">${esc(salon.nom)}</a>.`,
      `Votre rendez-vous sera confirmé dès que le salon aura validé l'acompte.`,
    ].filter(Boolean)),
  };
}

function mailAcompteValide(r: any, salon: any, quand: string) {
  return {
    subject: `Acompte validé — RDV confirmé chez ${salon.nom}`,
    html: mailHtml("Acompte validé : votre rendez-vous est confirmé", [
      `Bonjour ${esc(r.client_nom ?? "")},`,
      `<b>${esc(salon.nom)}</b> a bien reçu votre acompte. Votre rendez-vous du <b>${esc(quand)}</b> est confirmé.`,
    ]),
  };
}

function mailGerant(titre: string, r: any, quand: string) {
  return {
    subject: `Waqqti — ${titre}`,
    html: mailHtml(titre, [
      `<b>${esc(r.prestation_nom ?? "Prestation")}</b> · ${esc(quand)}`,
      `Client : <b>${esc(r.client_nom ?? "client")}</b> · ${esc(r.client_telephone ?? "—")}`,
      `<a href="${SITE}/pro/dashboard" style="color:#D26F1A">Ouvrir mon espace pro</a>`,
    ]),
  };
}

Deno.serve(async (req) => {
  // Vérif du secret partagé (le webhook Supabase doit envoyer x-webhook-secret)
  // Refus si le secret n'est pas configuré : sinon n'importe qui pourrait
  // appeler la fonction et faire partir des messages à nos frais.
  if (!WEBHOOK_SECRET) {
    console.error("❌ WEBHOOK_SECRET manquant : appel refusé (Supabase → Edge Functions → Secrets).");
    return new Response("server misconfigured", { status: 500 });
  }
  if (req.headers.get("x-webhook-secret") !== WEBHOOK_SECRET) {
    return new Response("unauthorized", { status: 401 });
  }

  let payload: any;
  try { payload = await req.json(); } catch { return new Response("bad json", { status: 400 }); }

  const type = payload.type;                 // "INSERT" | "UPDATE"
  const row = payload.record;                 // nouvelle ligne
  const old = payload.old_record;             // ancienne ligne (UPDATE)
  if (!row || !row.salon_id) return new Response("skip", { status: 200 });

  // Salon (nom + RIB + tél gérant + propriétaire pour l'e-mail de secours)
  const { data: salon } = await admin
    .from("salons").select("*").eq("id", row.salon_id).single();
  if (!salon) return new Response("no salon", { status: 200 });
  row._slug = salon.slug;

  const clientWa = toWa(row.client_telephone);
  const gerantWa = toWa(salon.telephone);
  const quand = fmtDate(row.date_rdv);

  // E-mails (secours quand le quota WhatsApp de la formule Solo est atteint)
  const clientMail = await emailClient(row);
  const gerantMail = await emailGerant(salon);
  const versClient = !!(clientWa || clientMail);
  const versGerant = !!(gerantWa || gerantMail);

  // Acompte attendu (pas encore validé) ?
  const acompteDu = (r: any) =>
    !!r && (r.acompte_statut === "en_attente" || r.acompte_statut === "refuse") &&
    Number(r.acompte_montant || 0) > 0;

  const demandeAcompte = () => notifier({
    salon,
    wa: { to: clientWa, template: "waqqti_demande_acompte",
          params: [salon.nom, fmtDA(row.acompte_montant), ribLine(salon)] },
    mail: { to: clientMail, ...mailDemandeAcompte(row, salon, quand) },
  });

  // RDV saisi par le salon lui-même (cliente qui appelle, ajout hors connexion
  // envoyé au retour d'internet) : le gérant le connaît déjà.
  const parSalon = row.source === "pro";
  // RDV déjà passé au moment de l'envoi (saisi hors connexion pendant une
  // coupure, ou noté après coup) : aucune confirmation à la cliente.
  const dejaPasse = !!row.date_rdv && Date.parse(row.date_rdv) < Date.now();

  try {
    if (type === "INSERT") {
      if (versClient && !dejaPasse) {
        if (acompteDu(row)) {
          // Acompte requis : PAS de message « confirmé ». Uniquement la demande
          // d'acompte, une seule fois pour cette réservation.
          if (await premierEnvoi(row.id, "demande_acompte")) await demandeAcompte();
        } else if (await premierEnvoi(row.id, "confirmation")) {
          await notifier({
            salon,
            wa: { to: clientWa, template: "waqqti_confirmation",
                  params: [row.client_nom ?? "client", salon.nom, row.prestation_nom ?? "prestation", quand] },
            mail: { to: clientMail, ...mailConfirmation(row, salon, quand) },
          });
        }
      }
      // Notification gérant (pas pour ses propres saisies)
      if (versGerant && !parSalon && await premierEnvoi(row.id, "nouveau_rdv")) {
        await notifier({
          salon,
          wa: { to: gerantWa, template: "waqqti_nouveau_rdv",
                params: [row.prestation_nom ?? "prestation", row.client_nom ?? "client",
                         row.client_telephone ?? "—", quand] },
          mail: { to: gerantMail, ...mailGerant("Nouveau rendez-vous", row, quand) },
        });
      }
    } else if (type === "UPDATE" && old) {
      if (row.statut === "annule") {
        return new Response("skip (annulé)", { status: 200 });
      }

      // Nouveau justificatif déposé (1er envoi OU renvoi après refus)
      // → prévenir le gérant une fois par cycle (l'échéance change à chaque refus).
      const nouveauJustif = !!row.justificatif_url && row.acompte_statut === "en_attente" &&
        (row.justificatif_url !== old.justificatif_url || old.acompte_statut === "refuse");
      if (nouveauJustif && versGerant
          && await premierEnvoi(row.id, "justif:" + (row.acompte_deadline ?? ""))) {
        await notifier({
          salon,
          wa: { to: gerantWa, template: "waqqti_nouveau_rdv",
                params: ["Justificatif d'acompte à vérifier", row.client_nom ?? "client",
                         row.client_telephone ?? "—", quand] },
          mail: { to: gerantMail, ...mailGerant("Justificatif d'acompte à vérifier", row, quand) },
        });
      }

      if (row.acompte_statut !== old.acompte_statut) {
        // Acompte validé → la réservation devient confirmée
        if (row.acompte_statut === "recu" && versClient
            && await premierEnvoi(row.id, "acompte_valide")) {
          await notifier({
            salon,
            wa: { to: clientWa, template: "waqqti_acompte_valide", params: [salon.nom, quand] },
            mail: { to: clientMail, ...mailAcompteValide(row, salon, quand) },
          });
        }
        // Justificatif refusé → redemander l'acompte, seulement si un reçu
        // avait réellement été envoyé (sinon c'est un doublon inutile).
        if (row.acompte_statut === "refuse" && versClient && old.justificatif_url
            && await premierEnvoi(row.id, "refus:" + (row.acompte_deadline ?? ""))) {
          await demandeAcompte();
        }
      }
    }
  } catch (e) {
    console.error(e);
  }

  return new Response("ok", { status: 200, headers: { "content-type": "text/plain" } });
});
