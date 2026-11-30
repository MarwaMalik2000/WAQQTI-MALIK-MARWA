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
//  Quota (cf. _shared/notifications.ts) : formule Solo = 1 500 WhatsApp / mois,
//  au-delà le rappel part par E-MAIL si le client en a un. Salon = illimité.
//
//  Prérequis :
//    • Colonne `rappel_envoye boolean default false` sur `reservations`
//    • Modèle Meta APPROUVÉ : rappel_rdv (langue fr, 2 variables)
//
//  Secrets (Supabase → Edge Functions → Secrets) :
//    WHATSAPP_TOKEN, WHATSAPP_PHONE_ID           (comme whatsapp-notify)
//    SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY     (auto-injectés)
//    RESEND_API_KEY, MAIL_FROM                   (e-mails de secours)
//    CRON_SECRET   = jeton partagé, comparé à l'en-tête x-cron-secret
// ============================================================================

import { admin, toWa, fmtDate, esc, mailHtml, notifier, emailClient } from "../_shared/notifications.ts";

const CRON_SECRET = Deno.env.get("CRON_SECRET") ?? "";

// Fenêtre : on rappelle les RDV qui ont lieu dans les prochaines 24 h.
const RAPPEL_AVANT_H = 24;

Deno.serve(async (req) => {
  // Refus si le secret n'est pas configuré : sinon n'importe qui pourrait
  // appeler la fonction et faire partir des messages à nos frais.
  if (!CRON_SECRET) {
    console.error("❌ CRON_SECRET manquant : appel refusé (Supabase → Edge Functions → Secrets).");
    return new Response("server misconfigured", { status: 500 });
  }
  if (req.headers.get("x-cron-secret") !== CRON_SECRET) {
    return new Response("unauthorized", { status: 401 });
  }

  const now = new Date();
  const limite = new Date(now.getTime() + RAPPEL_AVANT_H * 3600 * 1000);

  // RDV confirmés, à venir dans la fenêtre, pas encore rappelés,
  // et sans acompte encore dû (en attente ou refusé).
  const { data: rows, error } = await admin
    .from("reservations")
    .select("id, client_nom, client_telephone, client_email, client_user_id, prestation_nom, date_rdv, salon_id, salons(id, nom, owner, adresse)")
    .eq("statut", "confirme")
    .not("acompte_statut", "in", "(en_attente,refuse)")
    .eq("rappel_envoye", false)
    .gte("date_rdv", now.toISOString())
    .lte("date_rdv", limite.toISOString());

  if (error) {
    console.error("query error", error.message);
    return new Response("query error", { status: 500 });
  }

  const compte = { whatsapp: 0, email: 0, aucun: 0 };
  for (const r of rows ?? []) {
    const salon = Array.isArray(r.salons) ? r.salons[0] : (r as any).salons;
    if (!salon) continue;
    const wa = toWa(r.client_telephone);
    const mail = await emailClient(r);
    if (!wa && !mail) continue;
    const quand = fmtDate(r.date_rdv);

    // rappel_rdv attend 2 variables : {{1}} = nom du salon, {{2}} = date/heure
    // Formule Solo au-delà de 1 500 messages/mois → rappel par e-mail.
    // Les clients qui ont saisi un e-mail à la réservation reçoivent déjà
    // l'e-mail « Confirmez votre RDV » 24 h avant (rappel-confirmation) :
    // pas de second e-mail pour eux.
    const canal = await notifier({
      salon,
      secoursDejaCouvert: !!r.client_email,
      wa: wa ? { to: wa, template: "rappel_rdv", params: [salon.nom ?? "votre salon", quand] } : null,
      mail: {
        to: mail,
        subject: `Rappel : votre RDV chez ${salon.nom ?? "votre salon"}`,
        html: mailHtml("Rappel de votre rendez-vous", [
          `Bonjour ${esc(r.client_nom ?? "")},`,
          `Vous avez rendez-vous chez <b>${esc(salon.nom ?? "votre salon")}</b>${r.prestation_nom ? " pour <b>" + esc(r.prestation_nom) + "</b>" : ""} :`,
          `<b style="font-size:16px">${esc(quand)}</b>`,
          salon.adresse ? `📍 ${esc(salon.adresse)}` : "",
          `En cas d'empêchement, merci de prévenir le salon.`,
        ].filter(Boolean)),
      },
    });
    compte[canal]++;
    // Marqué dans tous les cas (même sans canal disponible) : on ne retente pas.
    await admin.from("reservations").update({ rappel_envoye: true }).eq("id", r.id);
  }

  return new Response(
    JSON.stringify({ candidats: rows?.length ?? 0, ...compte }),
    { status: 200, headers: { "content-type": "application/json" } },
  );
});
