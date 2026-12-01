-- ============================================================================
--  migration_admin_table_admins.sql
--  est_privilegie() reconnaît aussi les comptes listés dans public.admins.
--
--  En base, l'admin est enregistré dans la table public.admins (user_id), pas
--  avec profiles.role = 'admin'. Les policies le reconnaissaient déjà, mais
--  est_privilegie() non : les RPC admin (ordre de l'annuaire…) répondaient
--  « Réservé à l'administrateur ».
--
--  À exécuter une fois dans Supabase → SQL Editor. Relançable sans risque.
-- ============================================================================

create or replace function public.est_privilegie()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') in ('', 'service_role')
      or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
      or exists (select 1 from public.admins a where a.user_id = auth.uid());
$$;

-- Vérification : l'e-mail du ou des comptes admin.
select a.user_id, u.email
from public.admins a
left join auth.users u on u.id = a.user_id;
