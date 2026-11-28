// ============================================================================
//  WAQQTI — Edge Function : whatsapp-notify
//  Envoi automatique de messages WhatsApp via l'API Meta WhatsApp Business Cloud.
//  Déclenchée par un Database Webhook Supabase sur la table `reservations`
//  (INSERT + UPDATE). Le client n'a RIEN à faire : tout part automatiquement.
//
//  Événements couverts :
//    • INSERT  → sans acompte : confirmation de RDV au client
//              → avec acompte : UNIQUEMENT la demande d'acompte (pas de « confirmé »)
//              → notification "nouveau RDV" au gérant
//    • UPDATE  justificatif déposé        → alerte gérant « à vérifier »
//              acompte_statut 'recu'      → acompte validé = RDV confirmé (client)
//              acompte_statut 'refuse'    → redemande d'acompte (si un reçu existait)
//  Chaque message n'est envoyé qu'UNE fois (table notifications_envoyees).
//
//  Secrets à définir (Supabase → Edge Functions → Secrets) :
//    WHATSAPP_TOKEN      = token permanent de l'app Meta
//    WHATSAPP_PHONE_ID   = Phone Number ID du numéro WhatsApp Business
//    SUPABASE_URL        = auto-injecté par Supabase
//    SUPABASE_SERVICE_ROLE_KEY = auto-injecté (lecture salon/prix côté serveur)
//    WEBHOOK_SECRET      = jeton partagé, comparé à l'en-tête x-webhook-secret
//
//  ⚠️ Les modèles (templates) doivent être créés et APPROUVÉS dans Meta.
//     Noms attendus (langue fr) — voir le guide :
//       waqqti_confirmation, waqqti_demande_acompte,
//       waqqti_acompte_valide, waqqti_nouveau_rdv
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const GRAPH = "https://graph.facebook.com/v20.0";
const TOKEN = Deno.env.get("WHATSAPP_TOKEN")!;
const PHONE_ID = Deno.env.get("WHATSAPP_PHONE_ID")!;
const WEBHOOK_SECRET = Deno.env.get("WEBHOOK_SECRET") ?? "";

const admin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);

// N° algérien → format E.164 sans "+" attendu par l'API Meta (ex: 213770123456)
function toWa(raw: string | null): string | null {
  if (!raw) return null;
  let d = String(raw).replace(/[^\d+]/g, "");
  if (d.startsWith("+")) d = d.slice(1);
  if (d.startsWith("00")) d = d.slice(2);
  if (d.startsWith("0")) d = "213" + d.slice(1);
  if (/^[567]\d{8}$/.test(d)) d = "213" + d;
  return d;
}

function fmtDA(n: number | null): string {
  if (n == null) return "—";
  return Math.round(n).toLocaleString("fr-FR") + " DA";
}

function fmtDate(iso: string): string {
  try {
    return new Date(iso).toLocaleString("fr-FR", {
      dateStyle: "full", timeStyle: "short", timeZone: "Africa/Algiers",
    });
  } catch { return iso; }
}

// Envoi d'un template WhatsApp avec paramètres positionnels {{1}}, {{2}}, ...
async function sendTemplate(to: string, template: string, params: string[]) {
  const body = {
    messaging_product: "whatsapp",
    to,
    type: "template",
    template: {
      name: template,
      language: { code: "fr" },
      components: params.length
        ? [{ type: "body", parameters: params.map((t) => ({ type: "text", text: t })) }]
        : [],
    },
  };
  const res = await fetch(`${GRAPH}/${PHONE_ID}/messages`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const json = await res.json();
  if (!res.ok) console.error("WA error", template, JSON.stringify(json));
  return json;
}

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

Deno.serve(async (req) => {
  // Vérif du secret partagé (le webhook Supabase doit envoyer x-webhook-secret)
  if (WEBHOOK_SECRET && req.headers.get("x-webhook-secret") !== WEBHOOK_SECRET) {
    return new Response("unauthorized", { status: 401 });
  }

  let payload: any;
  try { payload = await req.json(); } catch { return new Response("bad json", { status: 400 }); }

  const type = payload.type;                 // "INSERT" | "UPDATE"
  const row = payload.record;                 // nouvelle ligne
  const old = payload.old_record;             // ancienne ligne (UPDATE)
  if (!row || !row.salon_id) return new Response("skip", { status: 200 });

  // Salon (nom + RIB + tél gérant)
  const { data: salon } = await admin
    .from("salons").select("*").eq("id", row.salon_id).single();
  if (!salon) return new Response("no salon", { status: 200 });

  const clientWa = toWa(row.client_telephone);
  const gerantWa = toWa(salon.telephone);
  const quand = fmtDate(row.date_rdv);

  // Acompte attendu (pas encore validé) ?
  const acompteDu = (r: any) =>
    !!r && (r.acompte_statut === "en_attente" || r.acompte_statut === "refuse") &&
    Number(r.acompte_montant || 0) > 0;

  try {
    if (type === "INSERT") {
      if (clientWa) {
        if (acompteDu(row)) {
          // Acompte requis : PAS de message « confirmé ». Uniquement la demande
          // d'acompte, une seule fois pour cette réservation.
          if (await premierEnvoi(row.id, "demande_acompte")) {
            await sendTemplate(clientWa, "waqqti_demande_acompte",
              [salon.nom, fmtDA(row.acompte_montant), ribLine(salon)]);
          }
        } else if (await premierEnvoi(row.id, "confirmation")) {
          await sendTemplate(clientWa, "waqqti_confirmation",
            [row.client_nom ?? "client", salon.nom, row.prestation_nom ?? "prestation", quand]);
        }
      }
      // Notification gérant
      if (gerantWa && await premierEnvoi(row.id, "nouveau_rdv")) {
        await sendTemplate(gerantWa, "waqqti_nouveau_rdv",
          [row.prestation_nom ?? "prestation", row.client_nom ?? "client",
           row.client_telephone ?? "—", quand]);
      }
    } else if (type === "UPDATE" && old) {
      if (row.statut === "annule") {
        return new Response("skip (annulé)", { status: 200 });
      }

      // Nouveau justificatif déposé (1er envoi OU renvoi après refus)
      // → prévenir le gérant une fois par cycle (l'échéance change à chaque refus).
      const nouveauJustif = !!row.justificatif_url && row.acompte_statut === "en_attente" &&
        (row.justificatif_url !== old.justificatif_url || old.acompte_statut === "refuse");
      if (nouveauJustif && gerantWa
          && await premierEnvoi(row.id, "justif:" + (row.acompte_deadline ?? ""))) {
        await sendTemplate(gerantWa, "waqqti_nouveau_rdv",
          ["Justificatif d'acompte à vérifier", row.client_nom ?? "client",
           row.client_telephone ?? "—", quand]);
      }

      if (row.acompte_statut !== old.acompte_statut) {
        // Acompte validé → la réservation devient confirmée
        if (row.acompte_statut === "recu" && clientWa
            && await premierEnvoi(row.id, "acompte_valide")) {
          await sendTemplate(clientWa, "waqqti_acompte_valide", [salon.nom, quand]);
        }
        // Justificatif refusé → redemander l'acompte, seulement si un reçu
        // avait réellement été envoyé (sinon c'est un doublon inutile).
        if (row.acompte_statut === "refuse" && clientWa && old.justificatif_url
            && await premierEnvoi(row.id, "refus:" + (row.acompte_deadline ?? ""))) {
          await sendTemplate(clientWa, "waqqti_demande_acompte",
            [salon.nom, fmtDA(row.acompte_montant), ribLine(salon)]);
        }
      }
    }
  } catch (e) {
    console.error(e);
  }

  return new Response("ok", { status: 200, headers: { "content-type": "text/plain" } });
});
