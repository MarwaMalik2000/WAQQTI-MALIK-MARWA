-- ============================================================================
--  migration_medias_salon.sql
--  Bucket Storage « medias » (logo, galerie, photos de formations, photos
--  d'avis) : droits d'écriture verrouillés.
--
--  Pourquoi : le bucket existe en ligne mais ses règles ne sont pas dans le
--  dépôt. Avec ce script :
--   • un gérant ne peut écrire / remplacer / supprimer QUE dans le dossier de
--     SON salon : medias/{id du salon dont il est owner}/… ;
--   • l'administrateur (table public.admins) peut écrire dans le dossier de
--     n'importe quel salon (logo + photos saisis à la création du salon) ;
--     profiles.role n'est volontairement PAS pris en compte ici (ancienne
--     faille d'escalade de rôle) ;
--   • un client connecté peut seulement AJOUTER une photo d'avis dans
--     medias/avis/{id d'un salon existant}/fichier (ni remplacer, ni supprimer) ;
--   • personne d'autre ne peut écrire ; la lecture reste publique via l'URL
--     publique (bucket public), sans permettre de lister le bucket ;
--   • 8 Mo maximum par fichier, images uniquement.
--
--  L'ORDRE des photos n'a pas besoin de nouvelle colonne : salons.photos est
--  déjà une liste ordonnée (la 1re photo s'affiche en premier).
--
--  À exécuter une fois dans Supabase → SQL Editor. Relançable sans risque.
--  Tout se fait dans une seule transaction : en cas d'erreur, rien ne change.
-- ============================================================================

begin;

-- ── 0. Avant : les règles actuelles du bucket (pour information) ────────────
--  (lancer seul si vous voulez les voir avant de les remplacer)
-- select policyname, cmd, roles, qual, with_check
-- from pg_policies
-- where schemaname = 'storage' and tablename = 'objects'
--   and (coalesce(qual,'') ilike '%medias%' or coalesce(with_check,'') ilike '%medias%');

-- ── 1. Bucket : public en lecture, images ≤ 8 Mo ────────────────────────────
insert into storage.buckets (id, name, public)
values ('medias', 'medias', true)
on conflict (id) do nothing;

update storage.buckets
set public = true,
    file_size_limit = 8 * 1024 * 1024,
    allowed_mime_types = array['image/jpeg','image/png','image/webp','image/heic','image/heif','image/gif']
where id = 'medias';

-- ── 2. Fonction d'autorisation (security definer : lit salons/admins
--       sans dépendre de leurs propres règles RLS) ─────────────────────────
create or replace function public.peut_ecrire_media_salon(p_name text)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select auth.uid() is not null and (
    -- administrateur Waqqti
    exists (select 1 from public.admins a where a.user_id = auth.uid())
    -- gérant : uniquement le dossier de son propre salon
    or exists (
      select 1 from public.salons s
      where s.owner = auth.uid()
        and s.id::text = (storage.foldername(p_name))[1]
    )
  );
$$;
revoke all on function public.peut_ecrire_media_salon(text) from public, anon;
grant execute on function public.peut_ecrire_media_salon(text) to authenticated;

create or replace function public.peut_ajouter_photo_avis(p_name text)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select auth.uid() is not null
     and (storage.foldername(p_name))[1] = 'avis'
     and array_length(storage.foldername(p_name), 1) = 2
     and exists (select 1 from public.salons s where s.id::text = (storage.foldername(p_name))[2]);
$$;
revoke all on function public.peut_ajouter_photo_avis(text) from public, anon;
grant execute on function public.peut_ajouter_photo_avis(text) to authenticated;

-- ── 3. Supprimer TOUTES les anciennes règles qui visent le bucket medias ────
do $$
declare p record;
begin
  for p in
    select policyname from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and (coalesce(qual,'') ilike '%medias%' or coalesce(with_check,'') ilike '%medias%')
  loop
    execute format('drop policy %I on storage.objects', p.policyname);
    raise notice 'Ancienne règle supprimée : %', p.policyname;
  end loop;
end $$;

-- ── 4. Nouvelles règles ─────────────────────────────────────────────────────
-- Gérant (son salon) + admin : ajouter, voir (nécessaire pour upsert),
-- remplacer, supprimer.
create policy "medias salon insert" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'medias' and public.peut_ecrire_media_salon(name));

create policy "medias salon select" on storage.objects
  for select to authenticated
  using (bucket_id = 'medias' and public.peut_ecrire_media_salon(name));

create policy "medias salon update" on storage.objects
  for update to authenticated
  using (bucket_id = 'medias' and public.peut_ecrire_media_salon(name))
  with check (bucket_id = 'medias' and public.peut_ecrire_media_salon(name));

create policy "medias salon delete" on storage.objects
  for delete to authenticated
  using (bucket_id = 'medias' and public.peut_ecrire_media_salon(name));

-- Client connecté : ajouter une photo d'avis (jamais remplacer / supprimer).
create policy "medias avis insert" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'medias' and public.peut_ajouter_photo_avis(name));

commit;

-- ── 5. Vérification : 5 règles attendues ────────────────────────────────────
select policyname, cmd
from pg_policies
where schemaname = 'storage' and tablename = 'objects'
  and (coalesce(qual,'') ilike '%medias%' or coalesce(with_check,'') ilike '%medias%')
order by policyname;
