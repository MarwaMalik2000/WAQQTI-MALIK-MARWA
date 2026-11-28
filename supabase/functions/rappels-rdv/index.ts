// ============================================================================
//  WAQQTI — Edge Function : rappels-rdv
//  Envoie un RAPPEL WhatsApp au client avant son rendez-vous (template rappel_rdv).
//  Conçue pour être appelée par une tâche planifiée (cron) une fois par jour.
//  Elle sélectionne les RDV confirmés dans les prochaines RAPPEL_AVANT_H heures
//  qui n'ont pas encore reçu de rappel, envoie le message, puis marque
//  `rappel_envoye = true` pour ne jamais renvoyer deux fois.
//
//  ⚠️ Un RDV avec acompte non validé n'est JAMAIS rappelé : il n'est pas
//     confirmé (statut 'en_attente', cf. migration_acompte_statut.sql) et on
//     exclut en plus tout acompte encore dû (double sécurité).
//
//  Prérequis :
//    • Colonne `rappel_envoye boolean default false` sur `reservations`
//    • Modèle Meta APPROUVÉ : rappel_rdv (langue fr, 2 variables)
//
//  Secrets (Supabase → Edge Functions → Secrets) :
//    WHATSAPP_TOKEN, WHATSAPP_PHONE_ID           (comme whatsapp-notify)
//    SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY     (auto-injectés)
//    CRON_SECRET   = jeton partagé, comparé à l'en-tête x-cron-secret
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const GRAPH = "https://graph.facebook.com/v20.0";
const TOKEN = Deno.env.get("WHATSAPP_TOKEN")!;
const PHONE_ID = Deno.env.get("WHATSAPP_PHONE_ID")!;
const CRON_SECRET = Deno.env.get("CRON_SECRET") ?? "";
const RESEND_API_KEY = Deno.env.get("RESEND_API_KEY") ?? "";
const MAIL_FROM = Deno.env.get("MAIL_FROM") ?? "Waqqti <no-reply@waqqti.com>";

// Fenêtre : on rappelle les RDV qui ont lieu dans les prochaines 24 h.
const RAPPEL_AVANT_H = 24;

const admin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);

function toWa(raw: string | null): string | null {
  if (!raw) return null;
  let d = String(raw).replace(/[^\d+]/g, "");
  if (d.startsWith("+")) d = d.slice(1);
  if (d.startsWith("00")) d = d.slice(2);
  if (d.startsWith("0")) d = "213" + d.slice(1);
  if (/^[567]\d{8}$/.test(d)) d = "213" + d;
  return d;
}

function fmtDate(iso: string): string {
  try {
    return new Date(iso).toLocaleString("fr-FR", {
      dateStyle: "full", timeStyle: "short", timeZone: "Africa/Algiers",
    });
  } catch { return iso; }
}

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
  return res.ok;
}

async function sendEmail(to: string, subject: string, html: string): Promise<boolean> {
  if (!RESEND_API_KEY) return false;
  try {
    const res = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${RESEND_API_KEY}`, "Content-Type": "application/json" },
      body: JSON.stringify({ from: MAIL_FROM, to, subject, html }),
    });
    if (!res.ok) console.error("mail error", await res.text());
    return res.ok;
  } catch (e) { console.error("mail exc", e); return false; }
}

// Alerte le gérant par email à 90% du quota (une seule fois par cycle)
async function checkQuotaAlert(salonId: string) {
  try {
    const { data } = await admin.rpc("alerte_quota_due", { p_salon_id: salonId });
    if (data && data.length) {
      const a = data[0];
      if (a.gerant_email) {
        const ok = await sendEmail(a.gerant_email, a.sujet, `<p>${a.message}</p>`);
        if (ok) await admin.from("salons").update({ quota_alerte_cycle: a.cycle_debut }).eq("id", salonId);
      }
    }
  } catch (e) { console.error("quotaAlert", e); }
}

Deno.serve(async (req) => {
  if (CRON_SECRET && req.headers.get("x-cron-secret") !== CRON_SECRET) {
    return new Response("unauthorized", { status: 401 });
  }

  const now = new Date();
  const limite = new Date(now.getTime() + RAPPEL_AVANT_H * 3600 * 1000);

  // RDV confirmés, à venir dans la fenêtre, pas encore rappelés,
  // et sans acompte encore dû (en attente ou refusé).
  const { data: rows, error } = await admin
    .from("reservations")
    .select("id, client_nom, client_telephone, prestation_nom, date_rdv, salon_id, salons(nom)")
    .eq("statut", "confirme")
    .not("acompte_statut", "in", "(en_attente,refuse)")
    .eq("rappel_envoye", false)
    .gte("date_rdv", now.toISOString())
    .lte("date_rdv", limite.toISOString());

  if (error) {
    console.error("query error", error.message);
    return new Response("query error", { status: 500 });
  }

  let envoyes = 0;
  const touched = new Set<string>();
  for (const r of rows ?? []) {
    const wa = toWa(r.client_telephone);
    if (!wa) continue;
    const salonNom = Array.isArray(r.salons) ? r.salons[0]?.nom : (r as any).salons?.nom;
    // rappel_rdv attend 2 variables : {{1}} = nom du salon, {{2}} = date/heure
    const ok = await sendTemplate(wa, "rappel_rdv", [
      salonNom ?? "votre salon",
      fmtDate(r.date_rdv),
    ]);
    if (ok) {
      await admin.from("reservations").update({ rappel_envoye: true }).eq("id", r.id);
      // journalise pour le décompte du quota
      try {
        await admin.from("messages_log").insert({
          salon_id: r.salon_id, reservation_id: r.id, canal: "whatsapp", type: "rappel",
        });
      } catch (e) { console.error("logMsg", e); }
      touched.add(r.salon_id);
      envoyes++;
    }
  }

  // Alerte quota (90%) pour les salons concernés
  for (const sid of touched) await checkQuotaAlert(sid);

  return new Response(
    JSON.stringify({ candidats: rows?.length ?? 0, envoyes }),
    { status: 200, headers: { "content-type": "application/json" } },
  );
});
