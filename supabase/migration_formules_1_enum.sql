-- ============================================================================
--  WAQQTI — migration_formules_1_enum.sql   (À LANCER EN PREMIER, SEUL)
--  Ajoute les 2 nouvelles formules à l'enum formule_t.
--
--  Pourquoi un fichier à part : PostgreSQL n'autorise pas l'utilisation d'une
--  nouvelle valeur d'enum dans la même transaction que sa création. Lancez ce
--  fichier (Run), puis migration_formules_2.sql.
--
--  Les anciennes valeurs (essentielle, confort, premium) restent dans l'enum
--  (PostgreSQL ne sait pas en retirer) mais ne sont plus proposées nulle part.
-- ============================================================================
alter type public.formule_t add value if not exists 'solo';
alter type public.formule_t add value if not exists 'salon';
