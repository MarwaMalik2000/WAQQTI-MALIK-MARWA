-- ============================================================================
--  WAQQTI — migration_temps_de_pose.sql  (2026-12-11)
--  Temps de pose : une cliente en plus pendant la pose d'un balayage.
--
--  Exemple (salon à 2 coiffeuses) : 2 balayages de 4 h à 9 h. Avec
--  « agenda bloqué 60 min, le matin », une 3e cliente peut être prise à
--  10 h (même pour un balayage de 4 h). Pas une 4e : le salon fixe le
--  nombre de clientes en plus (salons.places_pose, 1 par défaut).
--
--  • prestations.duree_blocage : minutes pendant lesquelles l'agenda est
--    bloqué (vide = toute la durée, comme avant).
--  • prestations.pose_periode : 'journee' | 'matin' | 'apres_midi' (RDV qui
--    commence avant / après 12 h, heure d'Algérie).
--  • reservations.duree_blocage : copie prise au moment du RDV (vide si la
--    pose ne s'applique pas à cette heure-là).
--  • salons.places_pose : clientes en plus, en même temps, au-delà du nombre
--    de coiffeuses (ou de sièges). 1 par défaut.
--  • creer_reservation : seuls ses 6 calculs de chevauchement changent ;
--    un trigger vérifie la limite « clientes en même temps ».
--  • get_occupation : nouvelle lecture des RDV du jour (durée complète)
--    pour que le site et l'appli n'affichent pas un créneau refusé ensuite.
--
--  À lancer dans Supabase → SQL Editor, AVANT de fusionner les PR.
--  Sans risque à relancer (y compris après l'ancienne version de ce fichier).
-- ============================================================================

-- ── 1. Colonnes ─────────────────────────────────────────────────────────────
alter table public.prestations  add column if not exists duree_blocage int;
alter table public.prestations  add column if not exists pose_periode text not null default 'journee';
alter table public.reservations add column if not exists duree_blocage int;
alter table public.salons       add column if not exists places_pose int not null default 1;

alter table public.prestations drop constraint if exists prestations_duree_blocage_check;
alter table public.prestations add constraint prestations_duree_blocage_check
  check (duree_blocage is null or (duree_blocage >= 5 and duree_blocage < duree_minutes));
alter table public.prestations drop constraint if exists prestations_pose_periode_check;
alter table public.prestations add constraint prestations_pose_periode_check
  check (pose_periode in ('journee', 'matin', 'apres_midi'));
alter table public.salons drop constraint if exists salons_places_pose_check;
alter table public.salons add constraint salons_places_pose_check
  check (places_pose between 0 and 10);

-- ── 2. Minutes réellement bloquées ──────────────────────────────────────────
create or replace function public.minutes_bloquees(p_duree int, p_blocage int)
returns int language sql immutable as $$
  select least(coalesce(p_blocage, p_duree, 30), coalesce(p_duree, 30));
$$;

-- La pose s'applique-t-elle à un RDV qui commence à cette heure-là ?
create or replace function public.pose_applicable(p_periode text, p_date timestamptz)
returns boolean language sql stable as $$
  select case coalesce(p_periode, 'journee')
    when 'matin'      then (p_date at time zone 'Africa/Algiers')::time <  time '12:00'
    when 'apres_midi' then (p_date at time zone 'Africa/Algiers')::time >= time '12:00'
    else true end;
$$;

create or replace function public.minutes_bloquees_prestation(p_prestation_id uuid, p_duree int, p_date timestamptz)
returns int language sql stable security definer set search_path = public as $$
  select public.minutes_bloquees(p_duree,
    (select case when public.pose_applicable(p.pose_periode, p_date) then p.duree_blocage end
       from public.prestations p where p.id = p_prestation_id));
$$;
-- Ancienne signature (première version de ce fichier) gardée pour compatibilité
create or replace function public.minutes_bloquees_prestation(p_prestation_id uuid, p_duree int)
returns int language sql stable security definer set search_path = public as $$
  select public.minutes_bloquees(p_duree,
    (select p.duree_blocage from public.prestations p where p.id = p_prestation_id));
$$;

-- ── 3. Chaque RDV garde son temps bloqué + limite de clientes en même temps ─
create or replace function public.reservations_blocage()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_bloc   int;
  v_salon  public.salons;
  v_cap    int;
  v_max    int;
  v_fin    timestamptz;
begin
  if new.prestation_id is not null then
    select case when public.pose_applicable(p.pose_periode, new.date_rdv) then p.duree_blocage end
      into v_bloc from public.prestations p where p.id = new.prestation_id;
  end if;
  if coalesce(new.source, 'public') = 'public' and not public.est_privilegie() then
    -- Réservation en ligne : toujours la valeur de la prestation
    new.duree_blocage := v_bloc;
  elsif tg_op = 'INSERT' and new.duree_blocage is null then
    -- RDV ajouté par le salon : celle de la prestation, sauf choix du gérant
    new.duree_blocage := v_bloc;
  elsif tg_op = 'UPDATE' and (new.prestation_id is distinct from old.prestation_id
                              or new.date_rdv is distinct from old.date_rdv) then
    new.duree_blocage := v_bloc;
  end if;
  if new.duree_blocage is not null
     and (new.duree_blocage < 5 or new.duree_blocage >= coalesce(new.duree_minutes, 30)) then
    new.duree_blocage := null;
  end if;

  -- Réservation en ligne : jamais plus de (coiffeuses + places_pose) clientes
  -- en même temps. Sans temps de pose, cette limite n'est jamais atteinte.
  if tg_op = 'INSERT' and coalesce(new.source, 'public') = 'public' and not public.est_privilegie() then
    select * into v_salon from public.salons where id = new.salon_id;
    if found and coalesce(v_salon.mode_reservation::text, '') <> 'journee' then
      select count(*) into v_cap from public.employes
       where salon_id = new.salon_id and actif = true;
      if v_cap = 0 then
        v_cap := coalesce((select capacite from public.siege_exceptions
                            where salon_id = new.salon_id
                              and jour = (new.date_rdv at time zone 'UTC')::date),
                          v_salon.nb_sieges, 1);
      end if;
      v_fin := new.date_rdv + make_interval(mins => coalesce(new.duree_minutes, 30));
      -- Nombre maximal de RDV déjà en cours à un même instant du nouveau RDV
      select coalesce(max(n), 0) into v_max from (
        select (select count(*) from public.reservations r
                 where r.salon_id = new.salon_id and r.statut <> 'annule'
                   and r.date_rdv <= t.pt
                   and r.date_rdv + make_interval(mins => r.duree_minutes) > t.pt) as n
          from (select new.date_rdv as pt
                union
                select r2.date_rdv from public.reservations r2
                 where r2.salon_id = new.salon_id and r2.statut <> 'annule'
                   and r2.date_rdv > new.date_rdv and r2.date_rdv < v_fin) t
      ) x;
      if v_max + 1 > v_cap + coalesce(v_salon.places_pose, 1) then
        raise exception 'Complet : plus de place sur ce créneau' using errcode = 'P0002';
      end if;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_resa_1_blocage on public.reservations;
create trigger trg_resa_1_blocage
  before insert or update of prestation_id, date_rdv, duree_minutes, duree_blocage on public.reservations
  for each row execute function public.reservations_blocage();

-- ── 4. creer_reservation : chevauchement calculé sur le temps bloqué ────────
do $$
declare
  v_def text;
  v_new text;
  v_nb  int;
begin
  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'creer_reservation'
   order by p.pronargs desc limit 1;
  if v_def is null then
    raise exception 'creer_reservation introuvable : rien n''a été modifié.';
  end if;
  if position('minutes_bloquees_prestation(p_prestation_id, p_duree, p_date_rdv)' in v_def) > 0 then
    raise notice 'creer_reservation déjà à jour.';
    return;
  end if;

  if position('minutes_bloquees' in v_def) > 0 then
    -- Première version de ce fichier déjà lancée : on ajoute l'heure du RDV
    v_new := replace(v_def, 'minutes_bloquees_prestation(p_prestation_id, p_duree)',
                            'minutes_bloquees_prestation(p_prestation_id, p_duree, p_date_rdv)');
  else
    v_new := replace(v_def, 'make_interval(mins => r.duree_minutes)',
                            'make_interval(mins => public.minutes_bloquees(r.duree_minutes, r.duree_blocage))');
    v_new := replace(v_new, 'make_interval(mins => duree_minutes)',
                            'make_interval(mins => public.minutes_bloquees(duree_minutes, duree_blocage))');
    v_new := replace(v_new, 'make_interval(mins => p_duree)',
                            'make_interval(mins => public.minutes_bloquees_prestation(p_prestation_id, p_duree, p_date_rdv))');
  end if;

  v_nb := (length(v_new) - length(replace(v_new, 'minutes_bloquees', ''))) / length('minutes_bloquees');
  if v_nb <> 6 or position('minutes_bloquees_prestation(p_prestation_id, p_duree, p_date_rdv)' in v_new) = 0 then
    raise exception 'creer_reservation ne ressemble pas à la version attendue (% calculs au lieu de 6) : rien n''a été modifié.', v_nb;
  end if;
  execute v_new;
  raise notice 'creer_reservation mise à jour (6 calculs de chevauchement).';
end $$;

-- ── 5. Créneaux pris (site + appli) : seulement le temps bloqué ─────────────
--  Depuis le module Formations, get_creneaux_pris appelle get_creneaux_pris_rdv.
do $$
declare v_nom text;
begin
  v_nom := case when to_regprocedure('public.get_creneaux_pris_rdv(uuid,date,uuid)') is not null
                then 'get_creneaux_pris_rdv' else 'get_creneaux_pris' end;
  execute format($f$
    create or replace function public.%I(p_salon_id uuid, p_jour date, p_employe_id uuid default null)
    returns table (date_rdv timestamptz, duree_minutes int, employe_id uuid)
    language sql stable security definer set search_path = public as $b$
      select r.date_rdv, public.minutes_bloquees(r.duree_minutes, r.duree_blocage), r.employe_id
        from public.reservations r
       where r.salon_id = p_salon_id
         and r.statut <> 'annule'
         and r.date_rdv::date = p_jour
         and (p_employe_id is null or r.employe_id = p_employe_id);
    $b$ $f$, v_nom);
  raise notice '% mise à jour.', v_nom;
end $$;

-- ── 6. Occupation du jour (durées complètes, sans données clientes) ─────────
create or replace function public.get_occupation(p_salon_id uuid, p_jour date)
returns table (date_rdv timestamptz, duree_minutes int)
language sql stable security definer set search_path = public as $$
  select r.date_rdv, r.duree_minutes
    from public.reservations r
   where r.salon_id = p_salon_id
     and r.statut <> 'annule'
     and r.date_rdv >= (p_jour::timestamp - interval '1 day') at time zone 'Africa/Algiers'
     and r.date_rdv <  (p_jour::timestamp + interval '1 day') at time zone 'Africa/Algiers';
$$;
grant execute on function public.get_occupation(uuid, date) to anon, authenticated;

-- ── Vérification (doit afficher 1 ligne : true | true | true) ──────────────
select
  exists (select 1 from information_schema.columns
           where table_name = 'prestations' and column_name = 'pose_periode') as colonnes_ok,
  exists (select 1 from information_schema.columns
           where table_name = 'salons' and column_name = 'places_pose') as places_ok,
  (select bool_and(pg_get_functiondef(p.oid) like '%minutes_bloquees_prestation(p_prestation_id, p_duree, p_date_rdv)%')
     from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'creer_reservation') as creer_reservation_ok;
