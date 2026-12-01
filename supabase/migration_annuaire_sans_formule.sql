-- ============================================================================
--  migration_annuaire_sans_formule.sql
--  L'annuaire public ne renvoie plus la formule du salon (essai / Solo / Salon).
--
--  Les RPC publiques annuaire_salons() et salons_proches() renvoyaient la
--  colonne « formule » aux visiteurs. Elle n'est plus affichée (annuaire.html)
--  et n'a pas à sortir de la base.
--
--  La base en ligne a des versions plus récentes de ces 2 fonctions que le
--  dépôt (logo, notes, catégories, horaires…). Ce script ne les réécrit donc
--  PAS à la main : il relit leur définition actuelle, en retire uniquement la
--  colonne « formule », puis les recrée à l'identique avec les mêmes droits.
--  Si une fonction n'a pas la forme attendue, le script s'arrête sans rien
--  modifier (tout est dans une seule transaction).
--
--  À exécuter une fois dans Supabase → SQL Editor. Relançable sans risque.
-- ============================================================================

do $$
declare
  f      record;
  def    text;
  neuf   text;
  args   text;
begin
  for f in
    select p.oid, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('annuaire_salons', 'salons_proches')
  loop
    def := pg_get_functiondef(f.oid);

    if def !~* '\mformule\M' then
      raise notice '% : formule déjà retirée, rien à faire.', f.proname;
      continue;
    end if;

    -- 1) colonne de retour : « formule formule_t, » (ou public.formule_t)
    neuf := regexp_replace(def, '\mformule\s+("?public"?\.)?"?formule_t"?\s*,\s*', '', 'i');
    -- 2) colonne sélectionnée : « s.formule, »
    neuf := regexp_replace(neuf, '\m[a-z_]+\.formule\M\s*,\s*', '', 'i');

    if neuf ~* '\mformule\M' then
      raise exception '% : forme inattendue, rien n''a été modifié. Définition actuelle :%', f.proname, E'\n' || def;
    end if;

    args := pg_get_function_identity_arguments(f.oid);
    execute format('drop function public.%I(%s)', f.proname, args);
    execute neuf;
    execute format('grant execute on function public.%I(%s) to anon, authenticated', f.proname, args);
    raise notice '% : formule retirée.', f.proname;
  end loop;
end $$;

-- Vérification : aucune ligne ne doit contenir « formule ».
select proname, pg_get_function_result(oid) as colonnes
from pg_proc
where pronamespace = 'public'::regnamespace
  and proname in ('annuaire_salons', 'salons_proches');
