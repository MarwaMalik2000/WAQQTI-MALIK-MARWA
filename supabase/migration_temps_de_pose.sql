-- ============================================================================
--  WAQQTI — migration_temps_de_pose.sql  (2026-12-11)
--  Temps de pose : l'agenda se libère avant la fin de la prestation.
--
--  Exemple : balayage de 4 h. La coiffeuse travaille la 1re heure, puis le
--  produit pose. Avec « agenda bloqué 60 min », une autre cliente peut être
--  prise à partir de 10 h (même une autre prestation de 4 h), alors que le
--  RDV de 9 h reste affiché de 9 h à 13 h dans l'agenda.
--
--  • prestations.duree_blocage : minutes pendant lesquelles l'agenda est
--    bloqué (vide = toute la durée, comme avant).
--  • reservations.duree_blocage : copie prise au moment du RDV (modifier la
--    prestation plus tard ne change pas les RDV déjà pris).
--  • creer_reservation et get_creneaux_pris ne comptent plus que ce temps
--    bloqué. Seules les expressions de durée sont modifiées dans la version en
--    ligne de creer_reservation (le reste de la fonction ne change pas).
--
--  À lancer une fois dans Supabase → SQL Editor, AVANT de fusionner les PR.
--  Sans risque à relancer.
-- ============================================================================

-- ── 1. Colonnes ─────────────────────────────────────────────────────────────
alter table public.prestations  add column if not exists duree_blocage int;
alter table public.reservations add column if not exists duree_blocage int;

alter table public.prestations drop constraint if exists prestations_duree_blocage_check;
alter table public.prestations add constraint prestations_duree_blocage_check
  check (duree_blocage is null or (duree_blocage >= 5 and duree_blocage < duree_minutes));

-- ── 2. Minutes réellement bloquées ──────────────────────────────────────────
create or replace function public.minutes_bloquees(p_duree int, p_blocage int)
returns int language sql immutable as $$
  select least(coalesce(p_blocage, p_duree, 30), coalesce(p_duree, 30));
$$;

create or replace function public.minutes_bloquees_prestation(p_prestation_id uuid, p_duree int)
returns int language sql stable security definer set search_path = public as $$
  select public.minutes_bloquees(p_duree,
    (select p.duree_blocage from public.prestations p where p.id = p_prestation_id));
$$;

-- ── 3. Chaque RDV garde le temps bloqué de sa prestation ────────────────────
create or replace function public.reservations_blocage()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_bloc int;
begin
  if new.prestation_id is not null then
    select p.duree_blocage into v_bloc from public.prestations p where p.id = new.prestation_id;
  end if;
  if coalesce(new.source, 'public') = 'public' and not public.est_privilegie() then
    -- Réservation en ligne : toujours la valeur de la prestation
    new.duree_blocage := v_bloc;
  elsif tg_op = 'INSERT' and new.duree_blocage is null then
    -- RDV ajouté par le salon : celle de la prestation, sauf choix du gérant
    new.duree_blocage := v_bloc;
  elsif tg_op = 'UPDATE' and new.prestation_id is distinct from old.prestation_id then
    new.duree_blocage := v_bloc;
  end if;
  if new.duree_blocage is not null
     and (new.duree_blocage < 5 or new.duree_blocage >= coalesce(new.duree_minutes, 30)) then
    new.duree_blocage := null;
  end if;
  return new;
end $$;

drop trigger if exists trg_resa_1_blocage on public.reservations;
create trigger trg_resa_1_blocage
  before insert or update of prestation_id, duree_minutes, duree_blocage on public.reservations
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
  if position('minutes_bloquees' in v_def) > 0 then
    raise notice 'creer_reservation déjà à jour.';
    return;
  end if;

  v_new := replace(v_def, 'make_interval(mins => r.duree_minutes)',
                          'make_interval(mins => public.minutes_bloquees(r.duree_minutes, r.duree_blocage))');
  v_new := replace(v_new, 'make_interval(mins => duree_minutes)',
                          'make_interval(mins => public.minutes_bloquees(duree_minutes, duree_blocage))');
  v_new := replace(v_new, 'make_interval(mins => p_duree)',
                          'make_interval(mins => public.minutes_bloquees_prestation(p_prestation_id, p_duree))');

  v_nb := (length(v_new) - length(replace(v_new, 'minutes_bloquees', ''))) / length('minutes_bloquees');
  if v_nb <> 6 then
    raise exception 'creer_reservation ne ressemble pas à la version attendue (% remplacements au lieu de 6) : rien n''a été modifié.', v_nb;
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

-- ── Vérification (doit afficher 1 ligne : true | true | true) ──────────────
select
  exists (select 1 from information_schema.columns
           where table_name = 'prestations' and column_name = 'duree_blocage') as colonne_prestations,
  exists (select 1 from information_schema.columns
           where table_name = 'reservations' and column_name = 'duree_blocage') as colonne_reservations,
  (select bool_and(pg_get_functiondef(p.oid) like '%minutes_bloquees%')
     from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'creer_reservation') as creer_reservation_ok;
