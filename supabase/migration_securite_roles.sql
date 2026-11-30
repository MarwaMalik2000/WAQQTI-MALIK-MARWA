-- ============================================================================
--  WAQQTI — migration_securite_roles.sql
--  Faille corrigée : un utilisateur connecté pouvait modifier SA ligne
--  public.profiles, y compris la colonne « role ». En se mettant 'admin',
--  il obtenait la policy « salons admin all » et est_privilegie() :
--  contrôle de tous les salons et contournement du Kill Switch.
--
--  Après cette migration :
--   • seul un appel privilégié (SQL Editor, service_role, admin déjà en place,
--     ou une fonction security definer appelée par un admin, comme
--     lier_salon_owner) peut changer « role » ;
--   • une ligne profil créée depuis le navigateur est toujours 'client' ;
--   • l'e-mail du profil (utilisé pour les notifications) ne peut plus être
--     changé depuis le navigateur ;
--   • le reste (nom, prénom, téléphone) reste modifiable par l'utilisateur.
--
--  À lancer une fois dans Supabase → SQL Editor. Sans risque à relancer.
--  Prérequis : est_privilegie() (migration_formules_2.sql).
-- ============================================================================

-- ── 1. Verrou sur role / email ───────────────────────────────────────────────
create or replace function public.profiles_verrou_role()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.est_privilegie() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.role := 'client';
  else
    new.role  := old.role;
    new.email := old.email;
    new.id    := old.id;
  end if;
  return new;
end $$;

drop trigger if exists trg_profiles_verrou_role on public.profiles;
create trigger trg_profiles_verrou_role
  before insert or update on public.profiles
  for each row execute function public.profiles_verrou_role();

-- ── 2. Policy d'insertion : un profil créé par le navigateur est 'client' ────
--  (double verrou avec le trigger ci-dessus)
drop policy if exists "profiles self insert" on public.profiles;
create policy "profiles self insert" on public.profiles
  for insert to authenticated
  with check (id = auth.uid() and role = 'client');

-- ============================================================================
--  CONTRÔLE — à lancer juste après, et à lire attentivement.
--  Liste tous les comptes 'admin' et 'gerant'. Il ne doit y avoir QUE ton
--  propre compte en 'admin'. Les gérants doivent tous posséder un salon.
-- ============================================================================
select p.email,
       p.role,
       p.created_at,
       (select string_agg(s.nom, ', ') from public.salons s where s.owner = p.id) as salons
  from public.profiles p
 where p.role in ('admin', 'gerant')
 order by p.role, p.created_at;

-- Si un compte inconnu apparaît en 'admin', remets-le en client
-- (remplace l'e-mail), puis vérifie ses salons dans admin.html :
--   update public.profiles set role = 'client' where email = 'inconnu@exemple.com';
--
-- Un gérant sans salon dans la colonne « salons » = suspect aussi :
--   update public.profiles set role = 'client' where email = '...';
