-- ============================================================================
--  WAQQTI — migration_formules_3_fin_essai.sql   (après migration_formules_2.sql)
--  Un salon abonné (Solo / Salon) n'a plus de date de fin d'essai.
--
--  Pourquoi : les versions de l'appli mobile déjà publiées (iOS 1.0.0, Android
--  en cours de validation) bloquent l'espace gérant dès que trial_end_date est
--  passée, MÊME si le salon paie. On efface donc la date dès que le salon
--  quitte l'essai. Le Kill Switch des salons en essai (J30 / J60) est inchangé.
--  Rejouable sans risque.
-- ============================================================================
create or replace function public.salons_efface_fin_essai()
returns trigger language plpgsql as $$
begin
  if new.formule::text <> 'trial' then
    new.trial_end_date := null;
  end if;
  return new;
end $$;

-- « zz » : passe après les autres triggers de salons (ordre alphabétique).
drop trigger if exists trg_salons_zz_fin_essai on public.salons;
create trigger trg_salons_zz_fin_essai
  before insert or update on public.salons
  for each row execute function public.salons_efface_fin_essai();

-- Salons déjà abonnés : on efface l'ancienne date d'essai.
update public.salons set trial_end_date = null
 where formule::text <> 'trial' and trial_end_date is not null;
