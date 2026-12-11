-- ════════════════════════════════════════════════════════════════════════════
--  ESSAI GRATUIT = 30 JOURS POUR TOUS (salons fondateurs compris)
--  Offre fondateurs depuis le 01/12/2026 : 1 mois offert (et non plus 2).
--
--  À exécuter UNE FOIS dans Supabase → SQL Editor (tout le fichier d'un coup).
--  1. duree_essai() renvoie 30 jours, même pour un fondateur.
--  2. Cocher / décocher « fondateur » ne décale plus la fin d'essai.
--  3. Remet TOUS les salons en essai à 30 jours à partir de maintenant
--     (date d'exécution du script).
--  Le Kill Switch (verifier_acces_salon + appli + site) coupe à trial_end_date :
--  il bloque donc l'espace gérant à J30.
-- ════════════════════════════════════════════════════════════════════════════

-- ── 1. Durée d'essai ────────────────────────────────────────────────────────
create or replace function public.duree_essai(p_fondateur boolean)
returns interval language sql immutable as $$
  select interval '30 days';
$$;

-- ── 2. Règles sur salons (même fonction que migration_formules_2.sql,
--       seul le bloc 4c change : plus de ±30 j quand on coche « fondateur »)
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

  -- 4c. Essai : 30 j pour tous. Cocher/décocher « fondateur » ne change
  --     plus la date de fin d'essai.
  if new.formule = 'trial' and new.trial_end_date is null then
    new.trial_end_date := coalesce(new.created_at, now()) + public.duree_essai(new.fondateur);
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

-- ── 3. RÉINITIALISATION : tous les salons en essai repartent sur 30 jours
--       à partir du moment où ce script est exécuté (décision Malik 11/12/2026).

-- 3a. APERÇU (ne modifie rien) : salons en essai, fin actuelle → nouvelle fin.
select nom, slug, fondateur,
       trial_end_date::date                     as fin_actuelle,
       (now() + interval '30 days')::date       as nouvelle_fin
  from public.salons
 where formule = 'trial'
 order by nom;

-- 3b. RÉINITIALISATION.
update public.salons
   set trial_end_date = now() + interval '30 days'
 where formule = 'trial';

-- 3c. VÉRIFICATION : chaque salon en essai doit afficher 30 jours restants.
select nom, slug, fondateur, trial_end_date::date as fin_essai,
       ceil(extract(epoch from (trial_end_date - now())) / 86400) as jours_restants
  from public.salons
 where formule = 'trial'
 order by nom;
