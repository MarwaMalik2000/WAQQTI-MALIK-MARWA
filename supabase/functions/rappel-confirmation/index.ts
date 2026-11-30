// ============================================================================
//  WAQQTI — Edge Function : rappel-confirmation
//  Envoyée automatiquement ~24 h avant chaque RDV : e-mail (Resend) demandant
//  au client de CONFIRMER sa venue ou d'ANNULER. Planifiée par pg_cron (horaire).
//
//  ⚠️ Uniquement les RDV au statut 'confirme' : un RDV dont l'acompte n'est pas
//     validé (statut 'en_attente') ne reçoit pas cet e-mail.
//
//  Secrets : RESEND_API_KEY, MAIL_FROM, WEBHOOK_SECRET, SUPABASE_* (auto).
//  Déploiement : supabase functions deploy rappel-confirmation
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const admin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);
const SITE = "https://www.waqqti.com";

Deno.serve(async (req) => {
  try {
    const WEBHOOK_SECRET = Deno.env.get("WEBHOOK_SECRET") ?? "";
    // Refus si le secret n'est pas configuré : sinon n'importe qui pourrait
  // appeler la fonction et faire partir des messages à nos frais.
  if (!WEBHOOK_SECRET) {
    console.error("❌ WEBHOOK_SECRET manquant : appel refusé (Supabase → Edge Functions → Secrets).");
    return new Response("server misconfigured", { status: 500 });
  }
  if (req.headers.get("x-webhook-secret") !== WEBHOOK_SECRET) {
      return new Response("unauthorized", { status: 401 });
    }
    const RESEND = Deno.env.get("RESEND_API_KEY");
    const FROM = Deno.env.get("MAIL_FROM") ?? "Waqqti <noreply@waqqti.com>";
    if (!RESEND) { console.error("❌ RESEND_API_KEY manquante."); return new Response("no resend", { status: 200 }); }

    const now = Date.now();
    const from = new Date(now + 23 * 3600 * 1000).toISOString();
    const to   = new Date(now + 25 * 3600 * 1000).toISOString();

    const { data: resas, error } = await admin
      .from("reservations")
      .select("id, client_nom, client_email, prestation_nom, date_rdv, annul_token, salons(nom)")
      .eq("statut", "confirme")
      .not("acompte_statut", "in", "(en_attente,refuse)")
      .eq("rappel_confirm_envoye", false)
      .not("client_email", "is", null)
      .gte("date_rdv", from).lte("date_rdv", to);
    if (error) console.error("select resas:", error.message);
    console.log(`rappel-confirmation : ${resas?.length ?? 0} RDV à confirmer.`);

    for (const r of (resas ?? [])) {
      const nomSalon = (r as any).salons?.nom ?? "votre salon";
      const quand = new Date(r.date_rdv).toLocaleString("fr-FR", { dateStyle: "full", timeStyle: "short", timeZone: "Africa/Algiers" });
      const base = `${SITE}/client/confirmer.html?id=${r.id}&t=${r.annul_token}`;
      const html = `
        <div style="font-family:Arial,sans-serif;max-width:520px;margin:auto">
          <h2 style="color:#F68423">Confirmez votre rendez-vous</h2>
          <p>Bonjour ${r.client_nom ?? ""},</p>
          <p>Vous avez un rendez-vous chez <b>${nomSalon}</b>${r.prestation_nom ? " pour <b>" + r.prestation_nom + "</b>" : ""} :</p>
          <p style="font-size:16px"><b>${quand}</b></p>
          <p>Merci de nous indiquer si vous viendrez :</p>
          <p>
            <a href="${base}&a=oui" style="display:inline-block;background:#2D9E5F;color:#fff;padding:12px 22px;border-radius:10px;text-decoration:none;font-weight:600;margin-right:8px">✓ Je confirme</a>
            <a href="${base}&a=non" style="display:inline-block;background:#fff;color:#C0272E;border:1.5px solid #C0272E;padding:12px 22px;border-radius:10px;text-decoration:none;font-weight:600">✕ Annuler</a>
          </p>
          <p style="color:#7A5030;font-size:12px">— Waqqti</p>
        </div>`;
      const res = await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: { Authorization: `Bearer ${RESEND}`, "Content-Type": "application/json" },
        body: JSON.stringify({ from: FROM, to: r.client_email, subject: `Confirmez votre RDV chez ${nomSalon}`, html }),
      });
      if (res.ok) {
        await admin.from("reservations").update({ rappel_confirm_envoye: true }).eq("id", r.id);
        console.log("✓ rappel envoyé à", r.client_email);
      } else {
        console.error("Resend err", res.status, await res.text());
      }
    }
    return new Response("ok", { status: 200 });
  } catch (e) {
    console.error("rappel-confirmation FATAL :", String(e));
    return new Response("error", { status: 200 });
  }
});
