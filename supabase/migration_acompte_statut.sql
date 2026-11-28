-- ============================================================================
--  WAQQTI — migration_acompte_statut.sql
--  Correctif : une réservation avec acompte n'est JAMAIS « Confirmée » tant que
--  l'acompte n'a pas été validé par le salon.
--
--  1) Règle d'or (trigger) : acompte en attente/refusé ⇒ statut 'en_attente'.
--     Acompte validé ('recu') ⇒ statut 'confirme'. Appliqué à TOUTE écriture
--     sur reservations (RPC, dashboard, appli mobile, Edge Function…).
--  2) Rattrapage des réservations déjà marquées « Confirmé » à tort.
--  3) Libération automatique du créneau si aucun justificatif avant l'échéance
--     (job pg_cron toutes les 10 min).
--  4) Journal anti-doublon des messages WhatsApp (utilisé par whatsapp-notify).
--
--  À coller dans Supabase → SQL Editor → Run. Rejouable sans risque.
-- ============================================================================

-- ── 1. Règle d'or : statut piloté par l'acompte ─────────────────────────────
create or replace function public.sync_statut_acompte()
returns trigger
language plpgsql as $$
begin
  -- On ne touche jamais à un RDV annulé / terminé / no-show.
  if new.statut in ('annule','termine','no_show') then
    return new;
  end if;

  if new.acompte_statut in ('en_attente','refuse') then
    -- Acompte pas encore validé → réservation en attente, quoi qu'on demande.
    new.statut := 'en_attente';
  elsif new.acompte_statut = 'recu' and new.statut = 'en_attente' then
    -- Acompte validé par le salon → réservation confirmée.
    new.statut := 'confirme';
  end if;

  -- Justificatif refusé → nouveau délai pour renvoyer un reçu valide.
  if tg_op = 'UPDATE'
     and new.acompte_statut = 'refuse'
     and old.acompte_statut is distinct from 'refuse' then
    new.acompte_deadline := public.acompte_deadline(new.date_rdv);
  end if;

  return new;
end $$;

drop trigger if exists trg_resa_sync_statut_acompte on public.reservations;
create trigger trg_resa_sync_statut_acompte
  before insert or update on public.reservations
  for each row execute function public.sync_statut_acompte();

-- ── 2. Rattrapage : RDV marqués « Confirmé » sans acompte validé ────
update public.reservations
   set statut = 'en_attente'
 where statut = 'confirme'
   and acompte_statut in ('en_attente','refuse');

-- ── 3. Libération automatique des créneaux non payés ────────────────────────
-- Annule les réservations dont l'échéance d'acompte est dépassée SANS
-- justificatif (ou dont le justificatif a été refusé et pas renvoyé).
-- Un justificatif déposé mais pas encore vérifié n'est jamais annulé
-- automatiquement : c'est au salon de trancher.
create or replace function public.liberer_acomptes_expires()
returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.reservations
     set statut = 'annule'
   where statut = 'en_attente'
     and acompte_deadline is not null
     and acompte_deadline < now()
     and (
       (acompte_statut = 'en_attente' and justificatif_url is null)
       or acompte_statut = 'refuse'
     );
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.liberer_acomptes_expires() from public, anon, authenticated;

-- Planification toutes les 10 min (pg_cron est disponible sur Supabase).
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'waqqti-liberer-acomptes';
  perform cron.schedule('waqqti-liberer-acomptes', '*/10 * * * *',
                        'select public.liberer_acomptes_expires()');
exception when others then
  raise notice 'pg_cron indisponible (%). Activez-le dans Database → Extensions puis relancez ce fichier.', sqlerrm;
end $$;

-- ── 4. Journal anti-doublon des notifications WhatsApp ──────────────────────
-- whatsapp-notify y inscrit (reservation, événement) AVANT d'envoyer :
-- si la ligne existe déjà, le message n'est pas renvoyé.
create table if not exists public.notifications_envoyees (
  reservation_id uuid not null references public.reservations(id) on delete cascade,
  evenement      text not null,
  created_at     timestamptz not null default now(),
  primary key (reservation_id, evenement)
);
alter table public.notifications_envoyees enable row level security;
-- Aucune policy : seul le service_role (Edge Functions) y accède.

-- ── 5. Statut lisible par le client (inchangé, ré-exposé pour l'appli) ──────
-- statut_reservation (migration_v2) renvoie déjà statut + acompte_statut.

-- ============================================================================
--  DIAGNOSTIC (à lancer à part, lecture seule) — qui envoie les rappels ?
--    select jobid, jobname, schedule, command from cron.job;
--    select * from supabase_functions.hooks order by id desc limit 20;
--  Tout envoi de rappel doit filtrer :  where statut = 'confirme'
-- ============================================================================
