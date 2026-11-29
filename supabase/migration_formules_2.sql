-- ============================================================================
--  WAQQTI — migration_formules_2.sql   (À LANCER APRÈS migration_formules_1_enum.sql)
--  Passage à 2 formules + salons fondateurs + compteur mensuel de messages.
--
--    SOLO  — 3 900 DA/mois : 2 agendas max · 1 catégorie de prestations ·
--            pas d'acompte · 1 500 messages WhatsApp / mois. Au-delà : plus de
--            WhatsApp, les notifications partent par e-mail (clients qui ont
--            un e-mail). Aucune facturation de messages supplémentaires.
--    SALON — 6 900 DA/mois : agendas illimités (3 et +) · 3 catégories ·
--            acompte · 1 post / mois sur les réseaux Waqqti · WhatsApp
--            illimité (compté, repère « usage raisonnable » ≈ 4 000 / mois,
--            rien n'est bloqué).
--    ESSAI — 30 jours, 60 jours pour un « salon fondateur » (30 places).
--            Pendant l'essai, tout est débloqué (niveau Salon).
--            Le Kill Switch (verifier_acces_salon) coupe à trial_end_date.
--
--  Tout est appliqué côté base (triggers) : site, dashboard ET appli mobile
--  sont soumis aux mêmes règles, quel que soit le client utilisé.
--
--  À coller dans Supabase → SQL Editor → Run. Rejouable sans risque.
--  ⚠️ Ne redéfinit PAS creer_reservation ni verifier_acces_salon (la base en
--     ligne a des versions plus récentes que le dépôt) : tout passe par des
--     triggers ajoutés à côté.
-- ============================================================================

-- ── 0. Colonnes ─────────────────────────────────────────────────────────────
alter table public.salons       add column if not exists fondateur     boolean not null default false;
alter table public.salons       add column if not exists categories    text[];      -- existe déjà en ligne (admin.html)
alter table public.reservations add column if not exists client_email  text;        -- e-mail facultatif saisi à la réservation
alter table public.reservations add column if not exists rappel_envoye boolean not null default false;

-- ── 1. Grille des formules (source unique de vérité) ────────────────────────
-- Les anciennes valeurs restent reconnues : essentielle → Solo, confort/premium → Salon.
create or replace function public.formule_code(p public.formule_t)
returns text language sql immutable as $$
  select case p::text
           when 'solo'        then 'solo'
           when 'essentielle' then 'solo'
           when 'trial'       then 'trial'
           else 'salon'
         end;
$$;

-- max_agendas / quota_whatsapp NULL = illimité.
create or replace function public.limites_formule(p public.formule_t)
returns table (
  code text, nom text, prix_mensuel int, max_agendas int, max_categories int,
  acompte boolean, quota_whatsapp int, usage_raisonnable int
)
language sql immutable as $$
  select c,
         case c when 'solo' then 'Solo' when 'salon' then 'Salon' else 'Essai' end,
         case c when 'solo' then 3900   when 'salon' then 6900    else 0 end,
         case c when 'solo' then 2      else null end,
         case c when 'solo' then 1      else 3 end,
         c <> 'solo',
         case c when 'solo' then 1500   else null end,
         case c when 'solo' then null   else 4000 end
  from (select public.formule_code(p) as c) x;
$$;

create or replace function public.limites_salon(p_salon_id uuid)
returns table (
  code text, nom text, prix_mensuel int, max_agendas int, max_categories int,
  acompte boolean, quota_whatsapp int, usage_raisonnable int
)
language sql stable security definer set search_path = public as $$
  select l.* from public.salons s, public.limites_formule(s.formule) l
  where s.id = p_salon_id;
$$;

grant execute on function public.formule_code(public.formule_t)    to anon, authenticated;
grant execute on function public.limites_formule(public.formule_t) to anon, authenticated;
grant execute on function public.limites_salon(uuid)               to anon, authenticated;

-- Durée d'essai : 30 j, 60 j pour un salon fondateur.
create or replace function public.duree_essai(p_fondateur boolean)
returns interval language sql immutable as $$
  select case when coalesce(p_fondateur, false) then interval '60 days' else interval '30 days' end;
$$;

-- Appel « privilégié » : SQL Editor / service_role (Edge Functions) / admin.
create or replace function public.est_privilegie()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') in ('', 'service_role')
      or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin');
$$;

-- Nombre d'éléments d'une liste (text[] ou jsonb), NULL = 0.
create or replace function public.nb_elements(p jsonb)
returns int language sql immutable as $$
  select case when p is null or jsonb_typeof(p) <> 'array' then 0 else jsonb_array_length(p) end;
$$;

-- ── 2. Bascule des salons existants vers les 2 formules ─────────────────────
update public.salons set formule = 'solo'  where formule = 'essentielle';
update public.salons set formule = 'salon' where formule in ('confort', 'premium');

-- Solo n'a pas d'acompte : on désactive l'acompte des prestations concernées.
update public.prestations p set acompte_actif = false
  from public.salons s
 where s.id = p.salon_id and p.acompte_actif
   and public.formule_code(s.formule) = 'solo';

-- Essais sans date de fin (accès illimité par erreur) : on fixe la date.
-- 3 jours de grâce minimum pour ne couper personne à l'improviste.
update public.salons
   set trial_end_date = greatest(created_at + public.duree_essai(fondateur), now() + interval '3 days')
 where formule = 'trial' and trial_end_date is null;

-- ── 3. Essai à la création : 30 j ou 60 j (fondateur) ───────────────────────
create or replace function public.set_trial_end()
returns trigger language plpgsql as $$
begin
  if new.formule = 'trial' and new.trial_end_date is null then
    new.trial_end_date := coalesce(new.created_at, now()) + public.duree_essai(new.fondateur);
  end if;
  return new;
end $$;

-- ── 4. Règles sur salons : verrou gérant, fondateurs, limites ───────────────
create or replace function public.salons_regles_formule()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_lim  record;
  v_nb   int;
  v_cats int;
begin
  -- 4a. Le gérant ne peut PAS modifier sa formule, son essai, son statut.
  --     (la policy « salons owner update » lui permet d'éditer son salon :
  --      sans ce verrou il pourrait contourner le Kill Switch.)
  if tg_op = 'UPDATE' and not public.est_privilegie() then
    new.formule        := old.formule;
    new.fondateur      := old.fondateur;
    new.trial_end_date := old.trial_end_date;
    new.actif          := old.actif;
    new.owner          := old.owner;
    new.categories     := old.categories;
  end if;

  -- 4b. Salons fondateurs : 30 places.
  if coalesce(new.fondateur, false)
     and (tg_op = 'INSERT' or not coalesce(old.fondateur, false)) then
    select count(*) into v_nb from public.salons where fondateur and id <> new.id;
    if v_nb >= 30 then
      raise exception 'Les 30 places « Salon fondateur » sont déjà attribuées.' using errcode = 'P0012';
    end if;
  end if;

  -- 4c. Essai : 30 j, 60 j pour un fondateur. Si on coche/décoche
  --     « fondateur » pendant l'essai, la date de fin bouge de 30 j.
  if new.formule = 'trial' then
    if new.trial_end_date is null then
      new.trial_end_date := coalesce(new.created_at, now()) + public.duree_essai(new.fondateur);
    elsif tg_op = 'UPDATE' and new.fondateur is distinct from old.fondateur then
      new.trial_end_date := new.trial_end_date
        + case when new.fondateur then interval '30 days' else interval '-30 days' end;
    end if;
  end if;

  -- 4d. Limites de la formule (vérifiées seulement quand elles changent,
  --     pour ne jamais bloquer une modification sans rapport).
  select * into v_lim from public.limites_formule(new.formule);

  if v_lim.max_agendas is not null then
    if (tg_op = 'INSERT' or new.nb_sieges is distinct from old.nb_sieges or new.formule is distinct from old.formule)
       and coalesce(new.nb_sieges, 1) > v_lim.max_agendas then
      raise exception 'La formule % est limitée à % agendas (sièges). Passez en formule Salon pour en ajouter.',
        v_lim.nom, v_lim.max_agendas using errcode = 'P0010';
    end if;
    if tg_op = 'UPDATE' and new.formule is distinct from old.formule then
      select count(*) into v_nb from public.employes where salon_id = new.id and actif;
      if v_nb > v_lim.max_agendas then
        raise exception 'Ce salon a % membres actifs : la formule % en autorise %. Désactivez des membres avant de changer de formule.',
          v_nb, v_lim.nom, v_lim.max_agendas using errcode = 'P0010';
      end if;
    end if;
  end if;

  if tg_op = 'INSERT' or new.formule is distinct from old.formule
     or new.categories is distinct from old.categories then
    v_cats := public.nb_elements(to_jsonb(new.categories));
    if v_cats > v_lim.max_categories then
      raise exception 'La formule % est limitée à % catégorie(s) de prestations (% sélectionnée(s)).',
        v_lim.nom, v_lim.max_categories, v_cats using errcode = 'P0013';
    end if;
  end if;

  -- 4e. Passage à une formule sans acompte : on coupe l'acompte des prestations.
  if tg_op = 'UPDATE' and not v_lim.acompte and new.formule is distinct from old.formule then
    update public.prestations set acompte_actif = false
     where salon_id = new.id and acompte_actif;
  end if;

  return new;
end $$;

drop trigger if exists trg_salons_formule on public.salons;
create trigger trg_salons_formule
  before insert or update on public.salons
  for each row execute function public.salons_regles_formule();

-- ── 5. Équipe : nombre d'agendas (membres actifs) ───────────────────────────
create or replace function public.employes_regles_formule()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_lim record; v_nb int;
begin
  if not coalesce(new.actif, true) then return new; end if;
  if tg_op = 'UPDATE' and old.actif and old.salon_id = new.salon_id then return new; end if;

  select * into v_lim from public.limites_salon(new.salon_id);
  if v_lim.max_agendas is null then return new; end if;

  select count(*) into v_nb from public.employes
   where salon_id = new.salon_id and actif and id <> new.id;
  if v_nb >= v_lim.max_agendas then
    raise exception 'La formule % est limitée à % agendas. Passez en formule Salon (6 900 DA/mois) pour ajouter un membre.',
      v_lim.nom, v_lim.max_agendas using errcode = 'P0010';
  end if;
  return new;
end $$;

drop trigger if exists trg_employes_formule on public.employes;
create trigger trg_employes_formule
  before insert or update on public.employes
  for each row execute function public.employes_regles_formule();

-- ── 6. Prestations : acompte réservé à la formule Salon ─────────────────────
create or replace function public.prestations_regles_formule()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_lim record;
begin
  if coalesce(new.acompte_actif, false) then
    select * into v_lim from public.limites_salon(new.salon_id);
    if not coalesce(v_lim.acompte, true) then
      raise exception 'L''acompte est inclus dans la formule Salon (6 900 DA/mois). La formule % ne le permet pas.',
        v_lim.nom using errcode = 'P0011';
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_prestations_formule on public.prestations;
create trigger trg_prestations_formule
  before insert or update on public.prestations
  for each row execute function public.prestations_regles_formule();

-- ── 7. Réservations : jamais d'acompte demandé sur une formule Solo ─────────
-- Filet de sécurité (ex. prestation restée avec acompte). Nommé « 0_… » pour
-- passer AVANT trg_resa_sync_statut_acompte (les triggers s'exécutent par
-- ordre alphabétique) : le RDV reste donc « confirmé ».
create or replace function public.reservations_regles_formule()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_lim record;
begin
  if new.acompte_statut in ('en_attente', 'refuse') then
    select * into v_lim from public.limites_salon(new.salon_id);
    if not coalesce(v_lim.acompte, true) then
      new.acompte_statut   := 'non_requis';
      new.acompte_montant  := null;
      new.acompte_deadline := null;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_resa_0_formule on public.reservations;
create trigger trg_resa_0_formule
  before insert on public.reservations
  for each row execute function public.reservations_regles_formule();

-- ── 8. Compteur mensuel de messages par salon ───────────────────────────────
-- Un mois = mois calendaire, heure d'Algérie. Remis à zéro chaque 1er du mois
-- (nouvelle ligne), l'historique est conservé.
create table if not exists public.messages_compteur (
  salon_id      uuid not null references public.salons(id) on delete cascade,
  mois          date not null,
  whatsapp      int  not null default 0,   -- WhatsApp réellement envoyés
  email         int  not null default 0,   -- e-mails envoyés
  bascule_email int  not null default 0,   -- dont : envoyés en e-mail faute de quota WhatsApp
  sans_canal    int  not null default 0,   -- quota atteint et aucun e-mail connu
  alerte_80     boolean not null default false,
  alerte_100    boolean not null default false,
  updated_at    timestamptz not null default now(),
  primary key (salon_id, mois)
);
alter table public.messages_compteur enable row level security;

drop policy if exists "compteur owner read" on public.messages_compteur;
create policy "compteur owner read" on public.messages_compteur
  for select to authenticated
  using (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid())
      or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin'));
-- Aucune policy d'écriture : seules les Edge Functions (service_role) écrivent.

create or replace function public.mois_courant()
returns date language sql stable as $$
  select (date_trunc('month', now() at time zone 'Africa/Algiers'))::date;
$$;

-- Réserve 1 message WhatsApp. Atomique (pas de dépassement même en parallèle).
-- Renvoie { autorise, envoyes, quota, alerte } — alerte = '80' ou 'limite'
-- la PREMIÈRE fois que le seuil est franchi dans le mois (sinon null).
create or replace function public.consommer_message_whatsapp(p_salon_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_quota  int;
  v_n      int;
  v_mois   date := public.mois_courant();
  v_alerte text := null;
begin
  select quota_whatsapp into v_quota from public.limites_salon(p_salon_id);

  insert into public.messages_compteur as c (salon_id, mois, whatsapp)
  values (p_salon_id, v_mois, 1)
  on conflict (salon_id, mois) do update
     set whatsapp = c.whatsapp + 1, updated_at = now()
   where v_quota is null or c.whatsapp < v_quota
  returning c.whatsapp into v_n;

  if v_n is null then
    update public.messages_compteur set alerte_100 = true, updated_at = now()
     where salon_id = p_salon_id and mois = v_mois and not alerte_100
    returning 'limite' into v_alerte;
    return jsonb_build_object('autorise', false, 'envoyes', v_quota, 'quota', v_quota, 'alerte', v_alerte);
  end if;

  if v_quota is not null and v_n >= ceil(v_quota * 0.8) then
    update public.messages_compteur set alerte_80 = true
     where salon_id = p_salon_id and mois = v_mois and not alerte_80
    returning '80' into v_alerte;
  end if;
  return jsonb_build_object('autorise', true, 'envoyes', v_n, 'quota', v_quota, 'alerte', v_alerte);
end $$;

-- Rend le message réservé si l'API WhatsApp a échoué.
create or replace function public.rendre_message_whatsapp(p_salon_id uuid)
returns void language sql security definer set search_path = public as $$
  update public.messages_compteur set whatsapp = greatest(whatsapp - 1, 0), updated_at = now()
   where salon_id = p_salon_id and mois = public.mois_courant();
$$;

-- Comptabilise un e-mail (p_bascule = envoyé à la place d'un WhatsApp)
-- ou un message perdu faute de canal (p_canal = 'aucun').
create or replace function public.compter_message_secours(p_salon_id uuid, p_canal text, p_bascule boolean default true)
returns void language sql security definer set search_path = public as $$
  insert into public.messages_compteur as c (salon_id, mois, email, bascule_email, sans_canal)
  values (p_salon_id, public.mois_courant(),
          case when p_canal = 'email' then 1 else 0 end,
          case when p_canal = 'email' and p_bascule then 1 else 0 end,
          case when p_canal = 'aucun' then 1 else 0 end)
  on conflict (salon_id, mois) do update
     set email         = c.email         + excluded.email,
         bascule_email = c.bascule_email + excluded.bascule_email,
         sans_canal    = c.sans_canal    + excluded.sans_canal,
         updated_at    = now();
$$;

revoke all on function public.consommer_message_whatsapp(uuid)           from public, anon, authenticated;
revoke all on function public.rendre_message_whatsapp(uuid)              from public, anon, authenticated;
revoke all on function public.compter_message_secours(uuid, text, boolean) from public, anon, authenticated;
grant execute on function public.consommer_message_whatsapp(uuid)           to service_role;
grant execute on function public.rendre_message_whatsapp(uuid)              to service_role;
grant execute on function public.compter_message_secours(uuid, text, boolean) to service_role;

-- Usage du mois pour le dashboard gérant (son salon) et l'admin (tous).
create or replace function public.usage_messages_mois(p_salon_id uuid default null)
returns table (
  salon_id uuid, mois date, formule text, quota_whatsapp int, usage_raisonnable int,
  whatsapp int, email int, bascule_email int, sans_canal int
)
language sql stable security definer set search_path = public as $$
  select s.id, public.mois_courant(), l.code, l.quota_whatsapp, l.usage_raisonnable,
         coalesce(c.whatsapp, 0), coalesce(c.email, 0), coalesce(c.bascule_email, 0), coalesce(c.sans_canal, 0)
  from public.salons s
  cross join lateral public.limites_formule(s.formule) l
  left join public.messages_compteur c on c.salon_id = s.id and c.mois = public.mois_courant()
  where (p_salon_id is null or s.id = p_salon_id)
    and (s.owner = auth.uid()
         or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin'));
$$;
grant execute on function public.usage_messages_mois(uuid) to authenticated;

-- ============================================================================
--  FIN — migration_formules_2.sql
--  Marquer un salon fondateur :  update salons set fondateur = true where slug = '…';
--  (ou bouton « ⭐ Fondateur » dans admin.html)
-- ============================================================================
