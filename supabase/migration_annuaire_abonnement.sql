-- ============================================================================
--  Waqqti — Annuaire : retirer les salons dont l'abonnement payé est expiré
--  À exécuter dans Supabase > SQL Editor APRÈS migration_abonnement_echeance.sql
--  (qui crée public.abonnement_a_jour).
--
--  Problème : verifier_acces_salon() ne regarde que l'essai (trial_end_date).
--  Un salon payant dont abonne_jusqu_au + 3 jours de grâce est dépassé reste
--  donc listé dans l'annuaire et « Autour de moi », alors que la réservation
--  est déjà bloquée par le trigger trg_resa_0_abonnement.
--
--  Méthode prudente : la base de production est en avance sur le dépôt, donc
--  on ne réécrit PAS la définition actuelle. On la renomme en
--  verifier_acces_salon_base(), puis on recrée verifier_acces_salon() qui
--  appelle la base ET abonnement_a_jour(). Les fonctions qui appellent
--  verifier_acces_salon() par son nom (annuaire_salons, salons_proches,
--  réservation, formations) suivent toutes la nouvelle règle.
--  Rejouable sans risque.
-- ============================================================================

do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'verifier_acces_salon_base'
  ) then
    alter function public.verifier_acces_salon(uuid) rename to verifier_acces_salon_base;
  end if;
end $$;

create or replace function public.verifier_acces_salon(p_salon_id uuid)
returns boolean
language sql stable security definer set search_path = public as $$
  select public.verifier_acces_salon_base(p_salon_id)
     and public.abonnement_a_jour(p_salon_id);
$$;

grant execute on function public.verifier_acces_salon(uuid) to anon, authenticated;
grant execute on function public.verifier_acces_salon_base(uuid) to anon, authenticated;

-- ── Vérification ─────────────────────────────────────────────────────────────
-- Les salons qui disparaissent de l'annuaire (a_jour = false) :
select nom, formule, abonne_jusqu_au,
       public.verifier_acces_salon_base(id) as ancien_acces,
       public.verifier_acces_salon(id)      as nouvel_acces
  from public.salons
 order by nouvel_acces, nom;

-- ── Retour arrière (si besoin) ───────────────────────────────────────────────
-- drop function public.verifier_acces_salon(uuid);
-- alter function public.verifier_acces_salon_base(uuid) rename to verifier_acces_salon;
