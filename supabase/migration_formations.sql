-- ============================================================================
--  WAQQTI — migration_formations.sql
--  Module « Formations » (sessions à dates fixes, sur 1 à plusieurs jours).
--  Décision Malik, 2026-12-05 (2ᵉ client : maquillage + formations makeup).
--
--  Principe :
--   • Nouvelle catégorie de salon « formations »
--       FR « Formations & Développement personnel » · AR « تطوير الذات ».
--     L'admin la coche dans admin.html. Seuls les salons qui l'ont voient
--     l'onglet « Formations » (dashboard + appli) et la section publique.
--     Elle ne compte PAS dans la limite de catégories de la formule
--     (Solo = 1 spécialité + les formations).
--   • La gérante crée une SESSION : titre, programme, photo, formatrice,
--     date de début + nombre de jours, horaires, places, prix, acompte.
--   • La cliente réserve une PLACE (pas de créneau) via le RPC
--     inscrire_formation : seul point d'entrée, aucune insertion publique.
--     Kill Switch, places restantes et doublons vérifiés côté serveur.
--   • Les jours de la session sont BLOQUÉS dans l'agenda de la formatrice
--     (ou de tout le salon si aucune formatrice n'est choisie) :
--       - get_creneaux_pris renvoie ces plages (site + appli mobile, sans
--         nouvelle version de l'appli) ;
--       - un trigger sur reservations refuse tout RDV qui tomberait dessus
--         (page publique, appli, dashboard gérant).
--   • Acompte déclaratif, comme pour les RDV : reçu déposé dans le bucket
--     « justificatifs » ({salon_id}/{inscription_id}.ext), validé ou refusé
--     par la gérante. Place libérée automatiquement si aucun reçu avant
--     l'échéance (pg_cron toutes les 10 min).
--
--  À lancer une fois dans Supabase → SQL Editor → Run. Sans risque à relancer.
--  Ensuite : déployer l'Edge Function formations-notify + webhook + cron
--  (voir GUIDE-FORMATIONS.md).
-- ============================================================================

-- ── 0. Catégorie « formations » ─────────────────────────────────────────────
create or replace function public.salon_propose_formations(p_salon_id uuid)
returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select 'formations' = any(s.categories)
                     from public.salons s where s.id = p_salon_id), false);
$$;
grant execute on function public.salon_propose_formations(uuid) to anon, authenticated;

-- La catégorie « formations » est un module, pas une spécialité : elle ne
-- compte pas dans max_categories. On corrige la fonction EN PLACE (telle
-- qu'elle est en base) pour ne rien écraser d'autre.
do $$
declare v_def text; v_new text;
begin
  select pg_get_functiondef('public.salons_regles_formule()'::regprocedure) into v_def;
  if position('array_remove(new.categories, ''formations'')' in v_def) > 0 then
    raise notice 'salons_regles_formule : déjà à jour.';
  elsif position('public.nb_elements(to_jsonb(new.categories))' in v_def) > 0 then
    v_new := replace(v_def, 'public.nb_elements(to_jsonb(new.categories))',
                     'public.nb_elements(to_jsonb(array_remove(new.categories, ''formations'')))');
    execute v_new;
    raise notice 'salons_regles_formule : « formations » exclue de la limite de catégories.';
  else
    raise notice 'salons_regles_formule : comptage des catégories introuvable, non modifiée.';
  end if;
exception when undefined_function then
  raise notice 'salons_regles_formule absente : rien à faire.';
end $$;

-- ── 1. Tables ───────────────────────────────────────────────────────────────
create table if not exists public.formations_sessions (
  id           uuid primary key default gen_random_uuid(),
  salon_id     uuid not null references public.salons(id) on delete cascade,
  employe_id   uuid references public.employes(id) on delete set null,  -- formatrice (null = tout le salon)
  titre        text not null check (char_length(titre) between 2 and 120),
  description  text check (char_length(description) <= 2000),
  programme    text check (char_length(programme) <= 4000),
  photo_url    text,
  date_debut   date not null,
  nb_jours     int  not null default 1 check (nb_jours between 1 and 30),
  heure_debut  time not null default '09:00',
  heure_fin    time not null default '16:00',
  places       int  not null default 8 check (places between 1 and 200),
  prix         numeric(10,2) not null default 0 check (prix >= 0),
  acompte      numeric(10,2) not null default 0 check (acompte >= 0),
  statut       text not null default 'ouverte' check (statut in ('ouverte','annulee')),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  check (heure_fin > heure_debut)
);
create index if not exists idx_formations_salon on public.formations_sessions(salon_id, date_debut);
create index if not exists idx_formations_employe on public.formations_sessions(employe_id);

create table if not exists public.formations_inscriptions (
  id               uuid primary key default gen_random_uuid(),
  session_id       uuid not null references public.formations_sessions(id) on delete cascade,
  salon_id         uuid not null references public.salons(id) on delete cascade,
  client_nom       text not null,
  client_telephone text,
  client_email     text,
  client_user_id   uuid references auth.users(id) on delete set null,
  notes            text,
  statut           text not null default 'en_attente'
                     check (statut in ('en_attente','confirmee','annulee')),
  acompte_statut   acompte_statut_t not null default 'non_requis',
  acompte_montant  numeric(10,2),
  acompte_deadline timestamptz,
  justificatif_url text,
  annul_token      uuid not null default gen_random_uuid(),
  rappel_envoye    boolean not null default false,
  created_at       timestamptz not null default now()
);
create index if not exists idx_formins_session on public.formations_inscriptions(session_id);
create index if not exists idx_formins_salon   on public.formations_inscriptions(salon_id);
create index if not exists idx_formins_user    on public.formations_inscriptions(client_user_id);

-- Journal anti-doublon des messages (utilisé par formations-notify)
create table if not exists public.formations_notifications (
  inscription_id uuid not null references public.formations_inscriptions(id) on delete cascade,
  evenement      text not null,
  created_at     timestamptz not null default now(),
  primary key (inscription_id, evenement)
);

-- ── 2. Jours d'une session (heure d'Algérie) ────────────────────────────────
create or replace function public.formation_jours(
  p_debut date, p_nb int, p_h1 time, p_h2 time
) returns setof tstzrange
language sql stable set search_path = public as $$
  select tstzrange(((p_debut + i) + p_h1) at time zone 'Africa/Algiers',
                   ((p_debut + i) + p_h2) at time zone 'Africa/Algiers')
    from generate_series(0, greatest(p_nb, 1) - 1) as i;
$$;

-- Début (1ᵉʳ jour, heure de début) d'une session
create or replace function public.formation_debut(p_debut date, p_h1 time)
returns timestamptz
language sql stable as $$
  select (p_debut + p_h1) at time zone 'Africa/Algiers';
$$;

-- ── 3. Règles sur les sessions ──────────────────────────────────────────────
create or replace function public.formations_sessions_regles()
returns trigger
language plpgsql security definer set search_path = public as $$
declare v_nb int; v_acompte boolean;
begin
  new.updated_at := now();

  -- La formatrice doit appartenir au salon
  if new.employe_id is not null and not exists (
       select 1 from public.employes e where e.id = new.employe_id and e.salon_id = new.salon_id) then
    raise exception 'Cette formatrice n''appartient pas au salon.' using errcode = 'P0021';
  end if;

  -- Formule sans acompte (Solo) : pas d'acompte sur les sessions non plus
  select l.acompte into v_acompte from public.limites_salon(new.salon_id) l;
  if v_acompte is false then new.acompte := 0; end if;
  if new.acompte > new.prix then new.acompte := new.prix; end if;

  if tg_op = 'UPDATE' then
    -- On ne descend pas sous le nombre d'inscrites
    if new.places < old.places then
      select count(*) into v_nb from public.formations_inscriptions
       where session_id = new.id and statut in ('en_attente','confirmee');
      if new.places < v_nb then
        raise exception 'Il y a déjà % inscrite(s) : impossible de passer à % place(s).', v_nb, new.places
          using errcode = 'P0022';
      end if;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_formations_sessions_regles on public.formations_sessions;
create trigger trg_formations_sessions_regles
  before insert or update on public.formations_sessions
  for each row execute function public.formations_sessions_regles();

-- Session annulée → toutes les inscriptions actives sont annulées
-- (formations-notify prévient chaque inscrite par e-mail ; le dashboard
--  propose un message WhatsApp en un clic pour chacune).
create or replace function public.formations_sessions_annulation()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.statut = 'annulee' and old.statut is distinct from 'annulee' then
    update public.formations_inscriptions
       set statut = 'annulee'
     where session_id = new.id and statut in ('en_attente','confirmee');
  end if;
  return null;
end $$;

drop trigger if exists trg_formations_sessions_annulation on public.formations_sessions;
create trigger trg_formations_sessions_annulation
  after update of statut on public.formations_sessions
  for each row execute function public.formations_sessions_annulation();

-- ── 4. Règle d'or des inscriptions : statut piloté par l'acompte ────────────
create or replace function public.formations_inscriptions_statut()
returns trigger
language plpgsql as $$
begin
  if new.statut = 'annulee' then return new; end if;
  if new.acompte_statut in ('en_attente','refuse') then
    new.statut := 'en_attente';
  elsif new.acompte_statut in ('recu','non_requis') then
    new.statut := 'confirmee';
  end if;
  -- Reçu refusé → nouveau délai pour en renvoyer un valide
  if tg_op = 'UPDATE' and new.acompte_statut = 'refuse'
     and old.acompte_statut is distinct from 'refuse' then
    select public.acompte_deadline(public.formation_debut(s.date_debut, s.heure_debut))
      into new.acompte_deadline
      from public.formations_sessions s where s.id = new.session_id;
  end if;
  return new;
end $$;

drop trigger if exists trg_formations_inscriptions_statut on public.formations_inscriptions;
create trigger trg_formations_inscriptions_statut
  before insert or update on public.formations_inscriptions
  for each row execute function public.formations_inscriptions_statut();

-- ── 5. Blocage de l'agenda pendant une formation ────────────────────────────
-- Refuse tout RDV (public, appli, gérant) sur un jour de formation de la
-- formatrice, ou du salon entier si la session n'a pas de formatrice.
-- En « premier disponible », la formatrice occupée compte comme un siège pris.
create or replace function public.reservations_bloque_formations()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_plage tstzrange;
  v_sess  int;
  v_cap   int;
  v_exc   int;
  v_occ   int;
begin
  if new.statut in ('annule','termine','no_show') then return new; end if;
  if tg_op = 'UPDATE'
     and new.date_rdv = old.date_rdv
     and new.duree_minutes = old.duree_minutes
     and new.employe_id is not distinct from old.employe_id
     and old.statut not in ('annule') then
    return new;
  end if;

  v_plage := tstzrange(new.date_rdv, new.date_rdv + make_interval(mins => coalesce(new.duree_minutes, 30)));

  if exists (
    select 1
      from public.formations_sessions s
      cross join lateral public.formation_jours(s.date_debut, s.nb_jours, s.heure_debut, s.heure_fin) j
     where s.salon_id = new.salon_id
       and s.statut = 'ouverte'
       and j && v_plage
       and (s.employe_id is null or s.employe_id = new.employe_id)
  ) then
    raise exception 'Indisponible : une formation a lieu sur ce créneau.' using errcode = 'P0020';
  end if;

  -- « Premier disponible » (pas de membre choisi) : la formatrice en
  -- formation ne peut pas prendre ce RDV, elle occupe donc un siège.
  if new.employe_id is null then
    select count(*) into v_sess
      from public.formations_sessions s
      cross join lateral public.formation_jours(s.date_debut, s.nb_jours, s.heure_debut, s.heure_fin) j
     where s.salon_id = new.salon_id and s.statut = 'ouverte'
       and s.employe_id is not null and j && v_plage;
    if v_sess > 0 then
      select capacite into v_exc from public.siege_exceptions
       where salon_id = new.salon_id
         and jour = (new.date_rdv at time zone 'Africa/Algiers')::date;
      select coalesce(v_exc, s.nb_sieges, 1) into v_cap from public.salons s where s.id = new.salon_id;
      select count(*) into v_occ from public.reservations r
       where r.salon_id = new.salon_id and r.id <> new.id
         and r.statut not in ('annule')
         and tstzrange(r.date_rdv, r.date_rdv + make_interval(mins => r.duree_minutes)) && v_plage;
      if v_occ + v_sess >= v_cap then
        raise exception 'Complet : plus de place sur ce créneau (formation en cours).' using errcode = 'P0002';
      end if;
    end if;
  end if;

  return new;
end $$;

drop trigger if exists trg_resa_bloque_formations on public.reservations;
create trigger trg_resa_bloque_formations
  before insert or update on public.reservations
  for each row execute function public.reservations_bloque_formations();

-- get_creneaux_pris renvoie AUSSI les jours de formation. La version en base
-- (qui peut être plus récente que le dépôt) est gardée telle quelle sous le
-- nom get_creneaux_pris_rdv ; la nouvelle get_creneaux_pris l'appelle puis
-- ajoute les plages de formation. Site et appli mobile en profitent sans
-- changement de leur côté.
do $$
begin
  if to_regprocedure('public.get_creneaux_pris_rdv(uuid,date,uuid)') is null
     and to_regprocedure('public.get_creneaux_pris(uuid,date,uuid)') is not null then
    alter function public.get_creneaux_pris(uuid, date, uuid) rename to get_creneaux_pris_rdv;
  end if;

  if to_regprocedure('public.get_creneaux_pris_rdv(uuid,date,uuid)') is null then
    raise notice 'get_creneaux_pris(uuid,date,uuid) introuvable : blocage via le trigger uniquement.';
    return;
  end if;

  execute $f$
    create or replace function public.get_creneaux_pris(
      p_salon_id uuid, p_jour date, p_employe_id uuid default null)
    returns table (date_rdv timestamptz, duree_minutes int, employe_id uuid)
    language plpgsql stable security definer set search_path = public as $body$
    declare v_cap int;
    begin
      return query
        select x.date_rdv, x.duree_minutes, x.employe_id
          from public.get_creneaux_pris_rdv(p_salon_id, p_jour, p_employe_id) x;

      -- Session sans formatrice = tout le salon est pris : autant de lignes
      -- que de sièges/membres (l'appli compte les chevauchements).
      select greatest(coalesce(s.nb_sieges, 1),
                      (select count(*) from public.employes e where e.salon_id = s.id and e.actif)::int, 1)
        into v_cap from public.salons s where s.id = p_salon_id;

      return query
        select lower(j), (extract(epoch from upper(j) - lower(j)) / 60)::int, fs.employe_id
          from public.formations_sessions fs
          cross join lateral public.formation_jours(fs.date_debut, fs.nb_jours, fs.heure_debut, fs.heure_fin) j
          cross join lateral generate_series(1, case when fs.employe_id is null then coalesce(v_cap, 1) else 1 end) n
         where fs.salon_id = p_salon_id
           and fs.statut = 'ouverte'
           and (lower(j) at time zone 'Africa/Algiers')::date = p_jour
           and (p_employe_id is null or fs.employe_id is null or fs.employe_id = p_employe_id);
    end $body$;
  $f$;
  execute 'grant execute on function public.get_creneaux_pris(uuid, date, uuid) to anon, authenticated';
end $$;

-- ── 6. RLS ──────────────────────────────────────────────────────────────────
alter table public.formations_sessions      enable row level security;
alter table public.formations_inscriptions  enable row level security;
alter table public.formations_notifications enable row level security;  -- service_role uniquement

-- Sessions : la gérante gère les siennes (catégorie active + Kill Switch)
drop policy if exists "formations owner read" on public.formations_sessions;
create policy "formations owner read" on public.formations_sessions
  for select to authenticated
  using (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid())
         or public.est_privilegie());

drop policy if exists "formations owner write" on public.formations_sessions;
create policy "formations owner write" on public.formations_sessions
  for all to authenticated
  using (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid())
         or public.est_privilegie())
  with check (
    ( exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid())
      and public.salon_propose_formations(salon_id)
      and public.verifier_acces_salon(salon_id) )
    or public.est_privilegie()
  );
-- (Lecture publique : uniquement via le RPC formations_salon, qui ne
--  renvoie que les sessions ouvertes et à venir, avec les places restantes.)

-- Inscriptions : lecture par la gérante et par la cliente connectée.
-- Aucune insertion directe : tout passe par inscrire_formation.
drop policy if exists "formins owner read" on public.formations_inscriptions;
create policy "formins owner read" on public.formations_inscriptions
  for select to authenticated
  using (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid())
         or public.est_privilegie());

drop policy if exists "formins client read" on public.formations_inscriptions;
create policy "formins client read" on public.formations_inscriptions
  for select to authenticated
  using (client_user_id = auth.uid());

-- ── 7. RPC publics ──────────────────────────────────────────────────────────
-- Sessions à venir d'un salon, avec places restantes (page salon + appli).
create or replace function public.formations_salon(p_salon_id uuid)
returns table (
  id uuid, titre text, description text, programme text, photo_url text,
  date_debut date, nb_jours int, date_fin date, heure_debut time, heure_fin time,
  places int, places_restantes int, prix numeric, acompte numeric, formatrice text
)
language sql stable security definer set search_path = public as $$
  select fs.id, fs.titre, fs.description, fs.programme, fs.photo_url,
         fs.date_debut, fs.nb_jours, fs.date_debut + fs.nb_jours - 1,
         fs.heure_debut, fs.heure_fin, fs.places,
         greatest(fs.places - (select count(*) from public.formations_inscriptions i
                                where i.session_id = fs.id
                                  and i.statut in ('en_attente','confirmee'))::int, 0),
         fs.prix, fs.acompte, e.nom
    from public.formations_sessions fs
    join public.salons s on s.id = fs.salon_id
    left join public.employes e on e.id = fs.employe_id
   where fs.salon_id = p_salon_id
     and fs.statut = 'ouverte'
     and s.actif
     and 'formations' = any(s.categories)
     and public.verifier_acces_salon(s.id)
     and public.formation_debut(fs.date_debut, fs.heure_debut) > now()
   order by fs.date_debut, fs.heure_debut;
$$;
grant execute on function public.formations_salon(uuid) to anon, authenticated;

-- Réserver une place : SEUL point d'entrée des inscriptions.
create or replace function public.inscrire_formation(
  p_session_id uuid,
  p_client_nom text,
  p_client_tel text,
  p_email      text default null,
  p_notes      text default null
) returns public.formations_inscriptions
language plpgsql security definer set search_path = public as $$
declare
  v_s     public.formations_sessions;
  v_salon public.salons;
  v_nb    int;
  v_debut timestamptz;
  v_tel   text := nullif(btrim(p_client_tel), '');
  v_nom   text := nullif(btrim(p_client_nom), '');
  v_mail  text := nullif(btrim(p_email), '');
  v_row   public.formations_inscriptions;
begin
  if v_nom is null or char_length(v_nom) > 80 then
    raise exception 'Votre nom est requis.' using errcode = 'P0023';
  end if;
  if v_tel is null or char_length(regexp_replace(v_tel, '\D', '', 'g')) < 6
     or char_length(v_tel) > 25 then
    raise exception 'Votre numéro de téléphone est requis.' using errcode = 'P0023';
  end if;
  if v_mail is not null and (char_length(v_mail) > 120 or v_mail !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') then
    v_mail := null;
  end if;

  -- Verrou sur la session : deux inscriptions simultanées ne dépassent pas les places.
  select * into v_s from public.formations_sessions where id = p_session_id for update;
  if not found or v_s.statut <> 'ouverte' then
    raise exception 'Cette session n''est plus disponible.' using errcode = 'P0024';
  end if;

  select * into v_salon from public.salons where id = v_s.salon_id;
  if not public.verifier_acces_salon(v_s.salon_id) then
    raise exception 'Salon indisponible (essai expiré ou compte désactivé)' using errcode = 'P0001';
  end if;
  if not ('formations' = any(v_salon.categories)) then
    raise exception 'Ce salon ne propose pas de formations.' using errcode = 'P0024';
  end if;

  v_debut := public.formation_debut(v_s.date_debut, v_s.heure_debut);
  if v_debut <= now() then
    raise exception 'Cette session a déjà commencé.' using errcode = 'P0024';
  end if;

  -- Déjà inscrite avec ce numéro ?
  if exists (select 1 from public.formations_inscriptions i
              where i.session_id = v_s.id and i.statut in ('en_attente','confirmee')
                and regexp_replace(i.client_telephone, '\D', '', 'g') = regexp_replace(v_tel, '\D', '', 'g')) then
    raise exception 'Vous êtes déjà inscrite à cette session.' using errcode = 'P0025';
  end if;

  select count(*) into v_nb from public.formations_inscriptions i
   where i.session_id = v_s.id and i.statut in ('en_attente','confirmee');
  if v_nb >= v_s.places then
    raise exception 'Complet : plus de place dans cette session.' using errcode = 'P0002';
  end if;

  -- Acompte : compte client obligatoire (suivi dans « Mes réservations »)
  if v_s.acompte > 0 and auth.uid() is null then
    raise exception 'Connectez-vous pour réserver une place avec acompte.' using errcode = 'P0026';
  end if;

  insert into public.formations_inscriptions(
      session_id, salon_id, client_nom, client_telephone, client_email, client_user_id, notes,
      statut, acompte_statut, acompte_montant, acompte_deadline)
  values (
      v_s.id, v_s.salon_id, v_nom, v_tel, v_mail, auth.uid(), left(nullif(btrim(p_notes), ''), 500),
      case when v_s.acompte > 0 then 'en_attente' else 'confirmee' end,
      case when v_s.acompte > 0 then 'en_attente'::acompte_statut_t else 'non_requis'::acompte_statut_t end,
      case when v_s.acompte > 0 then v_s.acompte else null end,
      case when v_s.acompte > 0 then public.acompte_deadline(v_debut) else null end)
  returning * into v_row;

  return v_row;
end $$;
grant execute on function public.inscrire_formation(uuid, text, text, text, text) to anon, authenticated;

-- Suivi par la cliente (sans exposer les autres inscrites)
create or replace function public.statut_inscription_formation(p_id uuid)
returns table (id uuid, statut text, acompte_statut acompte_statut_t,
               acompte_montant numeric, recu_envoye boolean)
language sql stable security definer set search_path = public as $$
  select i.id, i.statut, i.acompte_statut, i.acompte_montant, i.justificatif_url is not null
    from public.formations_inscriptions i where i.id = p_id;
$$;
grant execute on function public.statut_inscription_formation(uuid) to anon, authenticated;

-- Reçu d'acompte : chemin {salon_id}/{inscription_id}.ext
create or replace function public.formation_justif_chemin_valide(p_name text)
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.formations_inscriptions i
     where i.salon_id::text = (storage.foldername(p_name))[1]
       and i.id::text       = split_part(storage.filename(p_name), '.', 1)
       and i.statut <> 'annulee'
       and i.acompte_statut in ('en_attente', 'refuse')
  )
  and array_length(storage.foldername(p_name), 1) = 1;
$$;
grant execute on function public.formation_justif_chemin_valide(text) to anon, authenticated;

drop policy if exists "justif formation upload" on storage.objects;
create policy "justif formation upload" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'justificatifs' and public.formation_justif_chemin_valide(name));

create or replace function public.attacher_justificatif_formation(p_inscription_id uuid, p_chemin text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.formations_inscriptions
     set justificatif_url = p_chemin,
         acompte_statut   = 'en_attente'
   where id = p_inscription_id
     and statut <> 'annulee'
     and acompte_statut in ('en_attente','refuse')
     and p_chemin like salon_id::text || '/' || id::text || '.%';
  if not found then
    raise exception 'Inscription introuvable ou acompte non requis';
  end if;
end $$;
grant execute on function public.attacher_justificatif_formation(uuid, text) to anon, authenticated;

-- ── 8. RPC gérante ──────────────────────────────────────────────────────────
-- p_decision : 'recu' (acompte validé = place confirmée), 'refuse' (reçu
-- refusé, la cliente peut en renvoyer un), 'annulee' (place annulée).
create or replace function public.statuer_inscription_formation(p_id uuid, p_decision text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_owner uuid;
begin
  if p_decision not in ('recu','refuse','annulee') then
    raise exception 'Décision invalide';
  end if;
  select s.owner into v_owner
    from public.formations_inscriptions i join public.salons s on s.id = i.salon_id
   where i.id = p_id;
  if not found or ((v_owner is null or v_owner <> auth.uid()) and not public.est_privilegie()) then
    raise exception 'Non autorisé';
  end if;
  if p_decision = 'annulee' then
    update public.formations_inscriptions set statut = 'annulee' where id = p_id;
  else
    update public.formations_inscriptions
       set acompte_statut = p_decision::acompte_statut_t
     where id = p_id and statut <> 'annulee' and acompte_statut <> 'non_requis';
  end if;
end $$;
grant execute on function public.statuer_inscription_formation(uuid, text) to authenticated;

-- ── 9. Libération automatique des places non payées ─────────────────────────
create or replace function public.liberer_inscriptions_expirees()
returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.formations_inscriptions
     set statut = 'annulee'
   where statut = 'en_attente'
     and acompte_deadline is not null
     and acompte_deadline < now()
     and ((acompte_statut = 'en_attente' and justificatif_url is null)
          or acompte_statut = 'refuse');
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.liberer_inscriptions_expirees() from public, anon, authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'waqqti-liberer-formations';
  perform cron.schedule('waqqti-liberer-formations', '*/10 * * * *',
                        'select public.liberer_inscriptions_expirees()');
exception when others then
  raise notice 'pg_cron indisponible (%). Activez-le dans Database → Extensions puis relancez ce fichier.', sqlerrm;
end $$;

-- ============================================================================
--  CONTRÔLE : salons qui proposent des formations
--  (pour activer : admin.html → Modifier le salon → cocher « Formations »)
-- ============================================================================
select nom, formule, categories from public.salons
 where 'formations' = any(categories) order by nom;
