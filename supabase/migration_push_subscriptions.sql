-- ============================================================================
--  WAQQTI — migration_push_subscriptions.sql
--  Correctif : « new row violates row-level security policy (USING expression)
--  for table push_subscriptions » quand un gérant clique sur
--  « Activer les notifications » (Paramètres du dashboard pro).
--
--  Cause : le dashboard fait un UPSERT (insert … on conflict (endpoint) do update).
--  Un upsert a besoin à la fois d'une policy INSERT et d'une policy UPDATE
--  (+ SELECT) pour le propriétaire. Et si cet appareil/navigateur avait déjà été
--  abonné pour un autre salon/compte, la ligne existante n'appartient pas au
--  gérant : la clause USING de l'UPDATE la refuse, même avec de bonnes policies.
--
--  Correctif :
--   1) Table et colonnes garanties (sans toucher aux données existantes).
--   2) Policies propres : le gérant lit/écrit/supprime les abonnements de SON salon.
--   3) RPC sécurisée enregistrer_push_subscription() : vérifie que le salon
--      appartient bien au gérant connecté, puis enregistre l'appareil (et le
--      ré-attribue s'il était lié à un autre salon). Le dashboard l'utilise.
--
--  À coller dans Supabase → SQL Editor → Run. Rejouable sans risque.
-- ============================================================================

-- ── 1. Table ────────────────────────────────────────────────────────────────
create table if not exists public.push_subscriptions (
  id           uuid primary key default gen_random_uuid(),
  salon_id     uuid not null references public.salons(id) on delete cascade,
  endpoint     text not null,
  subscription jsonb not null,
  created_at   timestamptz not null default now()
);
alter table public.push_subscriptions add column if not exists created_at timestamptz not null default now();
alter table public.push_subscriptions add column if not exists updated_at timestamptz not null default now();

-- L'upsert du dashboard se fait sur l'endpoint (un appareil = une ligne).
create unique index if not exists push_subscriptions_endpoint_uidx
  on public.push_subscriptions (endpoint);
create index if not exists push_subscriptions_salon_idx
  on public.push_subscriptions (salon_id);

alter table public.push_subscriptions enable row level security;

-- ── 2. Policies (on repart de zéro pour éviter une ancienne policy bancale) ──
do $$
declare p record;
begin
  for p in select policyname from pg_policies
           where schemaname = 'public' and tablename = 'push_subscriptions'
  loop
    execute format('drop policy if exists %I on public.push_subscriptions', p.policyname);
  end loop;
end $$;

create policy "push owner select" on public.push_subscriptions
  for select to authenticated
  using (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid()));

create policy "push owner insert" on public.push_subscriptions
  for insert to authenticated
  with check (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid()));

create policy "push owner update" on public.push_subscriptions
  for update to authenticated
  using      (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid()))
  with check (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid()));

create policy "push owner delete" on public.push_subscriptions
  for delete to authenticated
  using (exists (select 1 from public.salons s where s.id = salon_id and s.owner = auth.uid()));
-- NB : l'envoi des notifications (Edge Function) utilise la clé service_role,
--      qui contourne les RLS : rien à ajouter pour elle.

grant select, insert, update, delete on public.push_subscriptions to authenticated;

-- ── 3. RPC d'enregistrement (utilisée par pro/dashboard.html) ────────────────
create or replace function public.enregistrer_push_subscription(
  p_salon_id     uuid,
  p_endpoint     text,
  p_subscription jsonb
) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    raise exception 'Connexion requise' using errcode = '42501';
  end if;
  if not exists (select 1 from public.salons s where s.id = p_salon_id and s.owner = auth.uid()) then
    raise exception 'Ce salon ne vous appartient pas' using errcode = '42501';
  end if;
  if coalesce(p_endpoint, '') !~ '^https://' or p_subscription is null then
    raise exception 'Abonnement de notification invalide' using errcode = '22023';
  end if;

  insert into public.push_subscriptions (salon_id, endpoint, subscription)
  values (p_salon_id, p_endpoint, p_subscription)
  on conflict (endpoint) do update
    set salon_id     = excluded.salon_id,
        subscription = excluded.subscription,
        updated_at   = now();
end $$;

revoke all on function public.enregistrer_push_subscription(uuid, text, jsonb) from public, anon;
grant execute on function public.enregistrer_push_subscription(uuid, text, jsonb) to authenticated;

-- Recharge le cache de l'API pour que la RPC soit visible tout de suite.
notify pgrst, 'reload schema';
