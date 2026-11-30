-- ============================================================================
--  WAQQTI — migration_categories_2.sql
--  Nouvelles catégories de salons (décision Malik, 2026-11-30) :
--    coiffure     Coiffure (Hommes & Femmes)
--    onglerie     Onglerie
--    maquillage   Maquillage
--    regard       Beauté du regard
--    soin_visage  Soin du visage
--    spa          Spa & massage
--    bienetre     Bien-être
--
--  Les salons existants passent sur les nouvelles clés :
--    barber, coiffure_maquillage → coiffure
--    mariage                     → maquillage
--    bienetre_h                  → bienetre
--    onglerie, regard, soin_visage, spa → inchangées
--  Les doublons sont retirés (un salon « barber + coiffure_maquillage »
--  n'a plus qu'une fois « coiffure »), l'ordre est gardé.
--
--  À lancer une fois dans Supabase → SQL Editor. Sans risque à relancer.
--  (Le SQL Editor est privilégié : la limite de catégories par formule et le
--   verrou gérant ne bloquent pas cette mise à jour.)
-- ============================================================================

update public.salons s
   set categories = (
     select array_agg(c order by premiere)
       from (
         select case k
                  when 'barber'              then 'coiffure'
                  when 'coiffure_maquillage' then 'coiffure'
                  when 'mariage'             then 'maquillage'
                  when 'bienetre_h'          then 'bienetre'
                  else k
                end as c,
                min(i) as premiere
           from unnest(s.categories) with ordinality as t(k, i)
          group by 1
       ) x
   )
 where s.categories && array['barber', 'coiffure_maquillage', 'mariage', 'bienetre_h']::text[];

-- ============================================================================
--  CONTRÔLE : catégories de chaque salon après la mise à jour
-- ============================================================================
select nom, formule, categories
  from public.salons
 order by nom;
