-- ============================================================================
--  WAQQTI — migration_securite_stockage.sql
--  Bucket « justificatifs » (reçus d'acompte envoyés par les clients).
--
--  Avant : la policy « justif anon upload » laissait n'importe qui déposer
--  n'importe quel fichier, de n'importe quelle taille, n'importe où dans le
--  bucket (stockage payant rempli par un inconnu, fichiers piégés…).
--
--  Après :
--   • 10 Mo maximum par fichier, images uniquement (photo ou capture du reçu,
--     y compris le format HEIC des iPhone) ;
--   • le chemin doit être {salon_id}/{reservation_id}.ext d'une réservation
--     qui attend VRAIMENT un justificatif (acompte en attente ou refusé).
--
--  Ne change rien pour le gérant (policy « justif owner all » inchangée)
--  ni pour le code du site (config.js utilise déjà ce chemin).
--  À lancer une fois dans Supabase → SQL Editor. Sans risque à relancer.
-- ============================================================================

-- ── 1. Taille et types de fichiers ───────────────────────────────────────────
update storage.buckets
   set file_size_limit    = 10 * 1024 * 1024,
       allowed_mime_types = array['image/jpeg','image/png','image/webp','image/heic','image/heif']
 where id = 'justificatifs';

-- ── 2. Le chemin doit correspondre à une réservation qui attend un reçu ──────
--  security definer : le client anonyme ne peut pas lire la table
--  reservations (RLS), la fonction le fait pour lui sans rien lui renvoyer
--  d'autre que vrai / faux.
create or replace function public.justificatif_chemin_valide(p_name text)
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1
      from public.reservations r
     where r.salon_id::text = (storage.foldername(p_name))[1]
       and r.id::text       = split_part(storage.filename(p_name), '.', 1)
       and r.acompte_statut in ('en_attente', 'refuse')
  )
  and array_length(storage.foldername(p_name), 1) = 1;
$$;
grant execute on function public.justificatif_chemin_valide(text) to anon, authenticated;

drop policy if exists "justif anon upload" on storage.objects;
create policy "justif anon upload" on storage.objects
  for insert to anon, authenticated
  with check (
    bucket_id = 'justificatifs'
    and public.justificatif_chemin_valide(name)
  );

-- ============================================================================
--  CONTRÔLE (facultatif) : taille et types appliqués au bucket
-- ============================================================================
select id, file_size_limit, allowed_mime_types from storage.buckets where id = 'justificatifs';
