-- ============================================================================
--  WAQQTI — migration_coherence_reservations.sql
--  Audit n°3 (export du schéma en ligne, 2026-11-30).
--
--  Problème : creer_reservation fait confiance à ce que le navigateur envoie
--  (prix, durée, nom de la prestation, compte client, date). Avec la clé
--  publique, n'importe qui pouvait :
--   • réserver à 1 DA (et payer un acompte en pourcentage presque nul) ;
--   • déclarer une durée plus courte pour se glisser sur un créneau pris ;
--   • réserver à une date PASSÉE puis laisser un avis tout de suite :
--     faux avis à volonté (5★ pour soi, 1★ pour un concurrent) ;
--   • rattacher une réservation au compte d'un autre client.
--  Et trois anciennes fonctions restaient appelables par tout le monde :
--   • alerte_quota_due(salon) renvoyait l'e-mail du gérant de n'importe quel salon ;
--   • usage_messages(salon) donnait la consommation de n'importe quel salon ;
--   • reserver_siege : ancienne porte de réservation, plus utilisée.
--
--  Après :
--   • prix, durée et nom sont repris de la prestation du salon ;
--   • date passée refusée, compte client = celui qui est connecté ;
--   • un avis exige un RDV réservé AVANT sa date et honoré ;
--   • les trois anciennes fonctions ne sont plus appelables depuis
--     le site ou l'appli (les fonctions serveur gardent l'accès) ;
--   • le gérant ne peut plus supprimer un avis : il le signale, l'admin tranche.
--
--  Ne change rien pour le gérant (RDV source = 'pro') ni pour l'admin.
--  ⚠️ Ne redéfinit PAS creer_reservation ni creer_avis : triggers à côté.
--  Prérequis : est_privilegie() (migration_formules_2.sql).
--  À lancer une fois dans Supabase → SQL Editor. Sans risque à relancer.
-- ============================================================================

-- ── 1. Réservations en ligne : on recalcule ce que le client a envoyé ────────
create or replace function public.reservations_coherence()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_prest public.prestations;
  v_duree int;
begin
  if coalesce(new.source, 'public') <> 'public' or public.est_privilegie() then
    return new;
  end if;

  -- Date : ni dans le passé, ni à plus d'un an.
  -- Salon « à la journée » : l'heure est fictive (09:00), seul le jour compte.
  if new.date_rdv is null
     or (new.date_rdv at time zone 'Africa/Algiers')::date < (now() at time zone 'Africa/Algiers')::date
     or (new.date_rdv < now() - interval '5 minutes'
         and coalesce((select s.mode_reservation::text from public.salons s where s.id = new.salon_id), '') <> 'journee') then
    raise exception 'Ce créneau est déjà passé. Choisissez une autre date.'
      using errcode = 'P0040';
  end if;
  if new.date_rdv > now() + interval '1 year' then
    raise exception 'Date trop lointaine.' using errcode = 'P0040';
  end if;

  -- Compte client : uniquement celui qui est connecté (sinon aucun)
  if new.client_user_id is distinct from auth.uid() then
    new.client_user_id := auth.uid();
  end if;

  -- Collaborateur : doit appartenir au salon et être actif
  if new.employe_id is not null and not exists (
       select 1 from public.employes e
        where e.id = new.employe_id and e.salon_id = new.salon_id and e.actif) then
    raise exception 'Ce collaborateur n''est pas disponible.' using errcode = 'P0041';
  end if;

  -- Prestation : prix, durée et nom viennent de la base, pas du navigateur
  if new.prestation_id is not null then
    v_prest := (select p from public.prestations p
                 where p.id = new.prestation_id and p.salon_id = new.salon_id);
    if v_prest.id is null or not coalesce(v_prest.actif, false) then
      raise exception 'Cette prestation n''est plus proposée.' using errcode = 'P0041';
    end if;

    v_duree := coalesce(v_prest.duree_minutes, new.duree_minutes);
    -- Durée annoncée plus courte que la vraie : le créneau a été vérifié
    -- sur une durée fausse, on refuse.
    if new.duree_minutes is not null and v_duree > new.duree_minutes then
      raise exception 'Durée de la prestation incorrecte. Rechargez la page.'
        using errcode = 'P0041';
    end if;

    new.duree_minutes  := v_duree;
    new.prix           := v_prest.prix;
    new.prestation_nom := v_prest.nom;

    -- Acompte en pourcentage : recalculé sur le vrai prix
    if new.acompte_montant is not null and v_prest.acompte_type = 'pourcentage' then
      new.acompte_montant := round(v_prest.prix * v_prest.acompte_valeur / 100.0);
    end if;
  end if;

  return new;
end $$;

-- « 0_ » : passe avant trg_resa_sync_statut_acompte (ordre alphabétique).
drop trigger if exists trg_resa_0_coherence on public.reservations;
create trigger trg_resa_0_coherence
  before insert on public.reservations
  for each row execute function public.reservations_coherence();

-- ── 2. Avis : uniquement pour un vrai RDV, réservé avant sa date, honoré ─────
create or replace function public.avis_controle()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_ok boolean;
begin
  if public.est_privilegie() then
    return new;
  end if;

  v_ok := exists (
    select 1 from public.reservations r
     where r.id = new.reservation_id
       and r.salon_id = new.salon_id
       and r.created_at < r.date_rdv
       and r.date_rdv <= now()
       and r.statut::text not in ('annule', 'no_show', 'en_attente'));
  if not v_ok then
    raise exception 'Un avis ne peut être laissé qu''après un rendez-vous honoré.'
      using errcode = 'P0042';
  end if;
  return new;
end $$;

drop trigger if exists trg_avis_0_controle on public.avis;
create trigger trg_avis_0_controle
  before insert on public.avis
  for each row execute function public.avis_controle();

-- ── 3. Anciennes fonctions : plus appelables depuis le site ou l'appli ───────
revoke execute on function public.alerte_quota_due(uuid) from public, anon, authenticated;
revoke execute on function public.usage_messages(uuid)  from public, anon, authenticated;
revoke execute on function public.reserver_siege(uuid, uuid, text, integer, numeric, text, text, timestamptz, text, uuid)
  from public, anon, authenticated;

-- ── 4. Avis : le gérant ne supprime plus, il signale (décision Malik 2026-11-30)
--  Avant : la policy « avis owner delete » laissait le gérant effacer
--  n'importe quel avis de son salon, y compris les avis négatifs honnêtes.
--  Après : le gérant signale (RPC signaler_avis, déjà en place), l'admin
--  voit les signalements dans admin.html et décide.
drop policy if exists "avis owner delete" on public.avis;

drop policy if exists "avis admin delete" on public.avis;
create policy "avis admin delete" on public.avis
  for delete to authenticated
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin'));

drop policy if exists "signalements admin all" on public.avis_signalements;
create policy "signalements admin all" on public.avis_signalements
  for all to authenticated
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin'))
  with check (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin'));

-- ============================================================================
--  CONTRÔLE : avis déjà laissés sur un RDV réservé APRÈS sa date
--  (= faux avis probables). Vide = tout va bien.
-- ============================================================================
select s.nom as salon, a.note, a.auteur_nom, a.commentaire, a.created_at,
       r.date_rdv, r.created_at as reserve_le
  from public.avis a
  join public.reservations r on r.id = a.reservation_id
  join public.salons s on s.id = a.salon_id
 where r.created_at >= r.date_rdv
 order by a.created_at desc;
