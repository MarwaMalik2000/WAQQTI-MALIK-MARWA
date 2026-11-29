// ============================================================================
//  WAQQTI — _shared/notifications.ts
//  Envoi d'une notification en respectant le quota WhatsApp de la formule.
//
//    Solo  (3 900 DA) : 1 500 WhatsApp / mois. Quota atteint → plus de
//                       WhatsApp : le message part par E-MAIL si on connaît
//                       l'e-mail du destinataire, sinon il n'est pas envoyé.
//                       Aucun message n'est facturé en plus.
//    Salon (6 900 DA) : WhatsApp illimité (compté quand même).
//
//  Le compteur est tenu en base (messages_compteur, migration_formules_2.sql)
//  de façon atomique : deux webhooks simultanés ne peuvent pas dépasser 1 500.
//  Le gérant reçoit un e-mail à 80 % du quota puis quand il est atteint.
//
//  Secrets : WHATSAPP_TOKEN, WHATSAPP_PHONE_ID, RESEND_API_KEY, MAIL_FROM,
//            SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY (auto).
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const GRAPH = "https://graph.facebook.com/v20.0";
const TOKEN = Deno.env.get("WHATSAPP_TOKEN") ?? "";
const PHONE_ID = Deno.env.get("WHATSAPP_PHONE_ID") ?? "";
const RESEND_API_KEY = Deno.env.get("RESEND_API_KEY") ?? "";
const MAIL_FROM = Deno.env.get("MAIL_FROM") ?? "Waqqti <no-reply@waqqti.com>";
export const SITE = "https://www.waqqti.com";

export const admin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);

// ── Formats ─────────────────────────────────────────────────────────────────
// N° algérien → format E.164 sans "+" attendu par l'API Meta (ex: 213770123456)
export function toWa(raw: string | null | undefined): string | null {
  if (!raw) return null;
  let d = String(raw).replace(/[^\d+]/g, "");
  if (d.startsWith("+")) d = d.slice(1);
  if (d.startsWith("00")) d = d.slice(2);
  if (d.startsWith("0")) d = "213" + d.slice(1);
  if (/^[567]\d{8}$/.test(d)) d = "213" + d;
  return d || null;
}

export function fmtDA(n: number | null | undefined): string {
  if (n == null) return "—";
  return Math.round(Number(n)).toLocaleString("fr-FR") + " DA";
}

export function fmtDate(iso: string): string {
  try {
    return new Date(iso).toLocaleString("fr-FR", {
      dateStyle: "full", timeStyle: "short", timeZone: "Africa/Algiers",
    });
  } catch { return iso; }
}

export function esc(s: unknown): string {
  return String(s ?? "").replace(/[&<>"']/g, (c) =>
    ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
}

const emailValide = (e: unknown): e is string =>
  typeof e === "string" && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(e.trim());

// Gabarit HTML commun des e-mails (même charte que rappel-confirmation)
export function mailHtml(titre: string, lignes: string[]): string {
  return `
    <div style="font-family:Arial,sans-serif;max-width:520px;margin:auto;color:#3D1F00">
      <h2 style="color:#F68423;margin-bottom:12px">${titre}</h2>
      ${lignes.map((l) => `<p style="font-size:15px;line-height:1.6;margin:0 0 10px">${l}</p>`).join("")}
      <p style="color:#7A5030;font-size:12px;margin-top:22px">— Waqqti · <a href="${SITE}" style="color:#D26F1A">waqqti.com</a></p>
    </div>`;
}

// ── Canaux bruts ────────────────────────────────────────────────────────────
// Envoi d'un template WhatsApp avec paramètres positionnels {{1}}, {{2}}, ...
export async function sendTemplate(to: string, template: string, params: string[]): Promise<boolean> {
  if (!TOKEN || !PHONE_ID) { console.error("WhatsApp non configuré"); return false; }
  try {
    const res = await fetch(`${GRAPH}/${PHONE_ID}/messages`, {
      method: "POST",
      headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
      body: JSON.stringify({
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
      }),
    });
    if (!res.ok) console.error("WA error", template, await res.text());
    return res.ok;
  } catch (e) { console.error("WA exc", template, e); return false; }
}

export async function sendEmail(to: string, subject: string, html: string): Promise<boolean> {
  if (!RESEND_API_KEY) { console.error("RESEND_API_KEY manquante"); return false; }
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

// ── Destinataires ───────────────────────────────────────────────────────────
// E-mail du client : celui saisi à la réservation, sinon celui de son compte.
export async function emailClient(r: { client_email?: string | null; client_user_id?: string | null }) {
  if (emailValide(r.client_email)) return r.client_email!.trim();
  if (!r.client_user_id) return null;
  const { data } = await admin.from("profiles").select("email").eq("id", r.client_user_id).maybeSingle();
  if (emailValide(data?.email)) return data!.email.trim();
  try {
    const { data: u } = await admin.auth.admin.getUserById(r.client_user_id);
    if (emailValide(u?.user?.email)) return u!.user!.email!;
  } catch (_) { /* pas de compte */ }
  return null;
}

// E-mail du gérant : compte propriétaire du salon.
const cacheGerant = new Map<string, string | null>();
export async function emailGerant(salon: { id: string; owner?: string | null }) {
  if (!salon.owner) return null;
  if (cacheGerant.has(salon.id)) return cacheGerant.get(salon.id)!;
  let mail: string | null = null;
  const { data } = await admin.from("profiles").select("email").eq("id", salon.owner).maybeSingle();
  if (emailValide(data?.email)) mail = data!.email.trim();
  if (!mail) {
    try {
      const { data: u } = await admin.auth.admin.getUserById(salon.owner);
      if (emailValide(u?.user?.email)) mail = u!.user!.email!;
    } catch (_) { /* ignore */ }
  }
  cacheGerant.set(salon.id, mail);
  return mail;
}

// ── Alertes quota au gérant (80 % puis 100 %) ───────────────────────────────
async function alerteQuota(salon: any, alerte: string, quota: number) {
  const to = await emailGerant(salon);
  if (!to) { console.error("alerte quota : gérant sans e-mail", salon.id); return; }
  const nom = esc(salon.nom);
  if (alerte === "80") {
    await sendEmail(to, `Waqqti — 80 % de vos messages WhatsApp utilisés`, mailHtml(
      "Vous avez utilisé 80 % de vos messages WhatsApp",
      [
        `Bonjour, le salon <b>${nom}</b> a envoyé <b>${Math.ceil(quota * 0.8).toLocaleString("fr-FR")}</b> messages WhatsApp sur les <b>${quota.toLocaleString("fr-FR")}</b> inclus ce mois-ci dans la formule Solo.`,
        `Une fois la limite atteinte, vos clients continueront d'être prévenus <b>par e-mail</b> (s'ils ont renseigné leur adresse). Rien ne vous sera facturé en plus.`,
        `Besoin de WhatsApp illimité ? La formule <b>Salon (6 900 DA/mois)</b> l'inclut, avec l'acompte et jusqu'à 3 catégories.`,
      ],
    ));
  } else if (alerte === "limite") {
    await sendEmail(to, `Waqqti — limite de messages WhatsApp atteinte`, mailHtml(
      "Limite de messages WhatsApp atteinte",
      [
        `Le salon <b>${nom}</b> a utilisé ses <b>${quota.toLocaleString("fr-FR")}</b> messages WhatsApp du mois.`,
        `Jusqu'à la fin du mois, les confirmations et rappels partent <b>par e-mail</b> aux clients qui ont une adresse e-mail. Les messages WhatsApp reprennent automatiquement le 1<sup>er</sup> du mois prochain. Aucun frais supplémentaire.`,
        `Pour repasser en WhatsApp illimité dès maintenant, passez à la formule <b>Salon (6 900 DA/mois)</b> : répondez simplement à notre WhatsApp.`,
      ],
    ));
  }
}

// ── Envoi avec quota ────────────────────────────────────────────────────────
export type Canal = "whatsapp" | "email" | "aucun";

export interface Notification {
  salon: any;                                   // ligne salons (id, nom, owner…)
  wa: { to: string | null; template: string; params: string[] } | null;
  mail: { to: string | null; subject: string; html: string } | null;
  // true = un autre envoi couvre déjà le client par e-mail (ex. rappel-confirmation) :
  // pas d'e-mail de secours ici, et rien n'est compté comme « sans canal ».
  secoursDejaCouvert?: boolean;
}

/**
 * Envoie une notification : WhatsApp tant que le quota le permet, sinon e-mail.
 * Renvoie le canal réellement utilisé.
 */
export async function notifier(n: Notification): Promise<Canal> {
  const salonId = n.salon.id;
  let bascule = false;

  if (n.wa?.to) {
    let autorise = true;
    try {
      const { data, error } = await admin.rpc("consommer_message_whatsapp", { p_salon_id: salonId });
      if (error) {
        // Migration absente : on ne bloque pas les messages.
        console.error("quota rpc", error.message);
      } else if (data) {
        autorise = !!data.autorise;
        if (data.alerte && data.quota) await alerteQuota(n.salon, data.alerte, Number(data.quota));
      }
    } catch (e) { console.error("quota exc", e); }

    if (autorise) {
      if (await sendTemplate(n.wa.to, n.wa.template, n.wa.params)) return "whatsapp";
      // Échec de l'API Meta : on rend le message réservé et on tente l'e-mail.
      try { await admin.rpc("rendre_message_whatsapp", { p_salon_id: salonId }); } catch (_) { /* ignore */ }
    } else {
      bascule = true;
    }
  }

  if (bascule && n.secoursDejaCouvert) return "aucun";

  if (n.mail?.to && emailValide(n.mail.to)) {
    if (await sendEmail(n.mail.to.trim(), n.mail.subject, n.mail.html)) {
      try { await admin.rpc("compter_message_secours", { p_salon_id: salonId, p_canal: "email", p_bascule: bascule }); } catch (_) { /* ignore */ }
      return "email";
    }
  }

  if (bascule) {
    try { await admin.rpc("compter_message_secours", { p_salon_id: salonId, p_canal: "aucun", p_bascule: true }); } catch (_) { /* ignore */ }
  }
  return "aucun";
}
