-- ============================================================================
--  migration_ordre_annuaire.sql
--  L'admin choisit l'ordre des salons dans l'annuaire (site + appli).
--
--  • salons.ordre_annuaire : 1 = en tête. Vide = après les salons classés,
--    dans l'ordre par défaut (nom sur le site, note dans l'appli).
--  • Le gérant ne peut pas changer cette valeur (sinon il se mettrait en tête).
--  • RPC admin_ordonner_annuaire(ids) : enregistre l'ordre en un seul appel.
--  • « Autour de moi » reste trié par distance.
--
--  À exécuter une fois dans Supabase → SQL Editor. Relançable sans risque.
--  Prérequis : est_privilegie() (migration_formules_2.sql).
-- ============================================================================

alter table public.salons add column if not exists ordre_annuaire int;

create index if not exists salons_ordre_annuaire_idx
  on public.salons (ordre_annuaire nulls last);

-- ── Verrou gérant ───────────────────────────────────────────────────────────
create or replace function public.salons_verrou_ordre_annuaire()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.est_privilegie() then
    if tg_op = 'UPDATE' then
      new.ordre_annuaire := old.ordre_annuaire;
    else
      new.ordre_annuaire := null;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_salons_verrou_ordre_annuaire on public.salons;
create trigger trg_salons_verrou_ordre_annuaire
  before insert or update on public.salons
  for each row execute function public.salons_verrou_ordre_annuaire();

-- ── Enregistrer l'ordre (admin) ─────────────────────────────────────────────
-- p_ids : les salons dans l'ordre voulu. Les salons absents de la liste
-- repassent « non classés » (après les autres).
create or replace function public.admin_ordonner_annuaire(p_ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.est_privilegie() then
    raise exception 'Réservé à l''administrateur';
  end if;

  update public.salons s
     set ordre_annuaire = o.pos
    from unnest(p_ids) with ordinality as o(id, pos)
   where s.id = o.id
     and s.ordre_annuaire is distinct from o.pos::int;

  update public.salons
     set ordre_annuaire = null
   where ordre_annuaire is not null
     and not (id = any(coalesce(p_ids, '{}')));
end $$;

revoke all on function public.admin_ordonner_annuaire(uuid[]) from public, anon;
grant execute on function public.admin_ordonner_annuaire(uuid[]) to authenticated;
