-- ============================================================================
--  WAQQTI — migration_antispam_reservations.sql
--  Limites anti-abus sur les réservations EN LIGNE (source = 'public').
--
--  Problème : la protection anti-robot du formulaire (assets/antispam.js)
--  ne tourne que dans le navigateur. Avec la clé publique, n'importe qui peut
--  appeler creer_reservation en boucle : agenda rempli de faux RDV, et
--  surtout des messages WhatsApp payés par Waqqti envoyés à n'importe quel
--  numéro.
--
--  Limites (le gérant n'est pas concerné : ses RDV ont source = 'pro') :
--   • 3 RDV à venir maximum pour un même numéro dans un même salon ;
--   • 10 réservations par 24 h maximum pour un même numéro, tous salons ;
--   • 30 réservations en ligne par 10 minutes maximum pour un même salon
--     (rafale avec des numéros tous différents).
--  Un vrai client n'atteint jamais ces seuils.
--
--  ⚠️ Ne redéfinit PAS creer_reservation (la base en ligne a une version plus
--     récente que le dépôt) : la règle est un trigger ajouté à côté.
--  Prérequis : est_privilegie() (migration_formules_2.sql).
--  À lancer une fois dans Supabase → SQL Editor. Sans risque à relancer.
-- ============================================================================

-- Index pour que les comptages restent instantanés
create index if not exists idx_resa_created on public.reservations (created_at);
create index if not exists idx_resa_salon_created on public.reservations (salon_id, created_at);

create or replace function public.reservations_antispam()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_tel text;   -- 9 derniers chiffres du numéro : 0770…, +213770…, 00213770… = même client
  v_nb  int;
begin
  if coalesce(new.source, 'public') <> 'public' or public.est_privilegie() then
    return new;
  end if;

  v_tel := right(regexp_replace(coalesce(new.client_telephone, ''), '\D', '', 'g'), 9);

  if length(v_tel) = 9 then
    v_nb := (select count(*) from public.reservations r
              where r.salon_id = new.salon_id
                and right(regexp_replace(coalesce(r.client_telephone, ''), '\D', '', 'g'), 9) = v_tel
                and r.date_rdv >= now()
                and r.statut::text not in ('annule', 'no_show'));
    if v_nb >= 3 then
      raise exception 'Vous avez déjà 3 rendez-vous à venir dans ce salon. Annulez-en un ou contactez le salon.'
        using errcode = 'P0030';
    end if;

    v_nb := (select count(*) from public.reservations r
              where r.created_at > now() - interval '24 hours'
                and r.client_telephone is not null
                and right(regexp_replace(r.client_telephone, '\D', '', 'g'), 9) = v_tel);
    if v_nb >= 10 then
      raise exception 'Trop de réservations avec ce numéro aujourd''hui. Réessayez demain.'
        using errcode = 'P0031';
    end if;
  end if;

  v_nb := (select count(*) from public.reservations r
            where r.salon_id = new.salon_id
              and r.source = 'public'
              and r.created_at > now() - interval '10 minutes');
  if v_nb >= 30 then
    raise exception 'Trop de réservations en même temps pour ce salon. Réessayez dans quelques minutes.'
      using errcode = 'P0032';
  end if;

  return new;
end $$;

-- « 0_ » : passe avant les autres triggers de réservation (ordre alphabétique).
drop trigger if exists trg_resa_0_antispam on public.reservations;
create trigger trg_resa_0_antispam
  before insert on public.reservations
  for each row execute function public.reservations_antispam();
