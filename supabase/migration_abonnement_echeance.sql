-- ============================================================================
--  WAQQTI — migration_abonnement_echeance.sql
--  Kill Switch des ABONNÉS : un salon Solo / Salon qui ne paie pas son mois
--  est bloqué, comme un essai expiré.
--
--   • salons.abonne_jusqu_au (date) = dernier jour payé.
--       NULL = pas d'échéance suivie (salons existants : rien ne change
--       tant que tu n'as pas enregistré un paiement pour eux).
--   • 3 jours de grâce : bloqué à partir de abonne_jusqu_au + 4 jours.
--   • Quand l'admin passe un salon d'Essai à Solo / Salon sans date,
--     abonne_jusqu_au = aujourd'hui + 1 mois (le 1er mois est payé).
--   • admin_enregistrer_paiement(salon, mois) : prolonge de 1 ou 3 mois (12 accepté aussi)
--     à partir de l'échéance (ou d'aujourd'hui si elle est déjà passée).
--   • Le gérant ne peut pas modifier cette date.
--   • Un salon bloqué ne reçoit plus de NOUVELLE réservation (trigger sur
--     reservations, comme les règles des formules : site ET appli mobile).
--
--  ⚠️ Ne redéfinit PAS verifier_acces_salon ni creer_reservation (la base
--     en ligne a des versions plus récentes que le dépôt) : tout passe par
--     des triggers ajoutés à côté.
--  Prérequis : est_privilegie() (migration_formules_2.sql).
--  À lancer une fois dans Supabase → SQL Editor. Sans risque à relancer.
-- ============================================================================

-- ── 1. Colonne ───────────────────────────────────────────────────────────────
alter table public.salons add column if not exists abonne_jusqu_au date;

-- ── 2. Règle unique : l'abonnement est-il à jour ? ───────────────────────────
create or replace function public.jours_grace_abonnement()
returns int language sql immutable as $$ select 3 $$;

create or replace function public.abonnement_a_jour(p_salon_id uuid)
returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((
    select s.formule::text = 'trial'
        or s.abonne_jusqu_au is null
        or (now() at time zone 'Africa/Algiers')::date
             <= s.abonne_jusqu_au + public.jours_grace_abonnement()
      from public.salons s
     where s.id = p_salon_id
  ), true);
$$;
grant execute on function public.abonnement_a_jour(uuid) to anon, authenticated;

-- ── 3. Verrou gérant + 1er mois au passage Essai → payant ────────────────────
create or replace function public.salons_regles_abonnement()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and not public.est_privilegie() then
    new.abonne_jusqu_au := old.abonne_jusqu_au;
    return new;
  end if;

  if new.formule::text <> 'trial'
     and new.abonne_jusqu_au is null
     and (tg_op = 'INSERT' or old.formule::text = 'trial') then
    new.abonne_jusqu_au := ((now() at time zone 'Africa/Algiers')::date + interval '1 month')::date;
  end if;
  return new;
end $$;

drop trigger if exists trg_salons_abonnement on public.salons;
create trigger trg_salons_abonnement
  before insert or update on public.salons
  for each row execute function public.salons_regles_abonnement();

-- ── 4. Plus de nouvelle réservation pour un abonnement impayé ────────────────
create or replace function public.reservations_regles_abonnement()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.est_privilegie() and not public.abonnement_a_jour(new.salon_id) then
    raise exception 'Ce salon ne prend plus de réservations en ligne pour le moment.'
      using errcode = 'P0020';
  end if;
  return new;
end $$;

-- « 0_ » : passe avant les autres triggers de réservation (ordre alphabétique).
drop trigger if exists trg_resa_0_abonnement on public.reservations;
create trigger trg_resa_0_abonnement
  before insert on public.reservations
  for each row execute function public.reservations_regles_abonnement();

-- ── 5. Admin : enregistrer un paiement ───────────────────────────────────────
create or replace function public.admin_enregistrer_paiement(p_salon_id uuid, p_mois int)
returns date
language plpgsql security definer set search_path = public as $$
declare
  v_auj  date := (now() at time zone 'Africa/Algiers')::date;
  v_fin  date;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role = 'admin') then
    raise exception 'Réservé à l''administrateur';
  end if;
  if p_mois not in (1, 3, 12) then
    raise exception 'Durée invalide (1, 3 ou 12 mois)';
  end if;

  if not exists (select 1 from public.salons where id = p_salon_id) then
    raise exception 'Salon introuvable';
  end if;
  -- (pas de « select … into » : l'éditeur SQL de Supabase le prend pour
  --  une création de table et y ajoute un « enable row level security »)
  v_fin := (select abonne_jusqu_au from public.salons where id = p_salon_id);

  -- On prolonge depuis l'échéance si elle n'est pas passée, sinon depuis aujourd'hui.
  v_fin := (greatest(coalesce(v_fin, v_auj), v_auj) + make_interval(months => p_mois))::date;

  update public.salons set abonne_jusqu_au = v_fin where id = p_salon_id;
  return v_fin;
end $$;
grant execute on function public.admin_enregistrer_paiement(uuid, int) to authenticated;

-- ============================================================================
--  CONTRÔLE : salons payants et leur échéance (NULL = pas encore suivie)
-- ============================================================================
select nom, formule, abonne_jusqu_au, public.abonnement_a_jour(id) as a_jour
  from public.salons
 where formule::text <> 'trial'
 order by abonne_jusqu_au nulls first, nom;
