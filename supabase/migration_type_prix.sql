-- Type de prix d'une prestation : fixe, « à partir de » ou fourchette (min – max)
-- prix     = prix fixe, prix de départ ou prix mini
-- prix_max = prix maxi (fourchette uniquement)
-- Les prix existants restent en « fixe » (sauf ceux qui avaient déjà un prix maxi).
-- Réservation, stats et acompte en % restent calculés sur « prix ».
-- Sans risque à relancer.

alter table public.prestations add column if not exists prix_max numeric(10,2);
alter table public.prestations add column if not exists prix_type text not null default 'fixe';

update public.prestations set prix_type = 'fourchette'
 where prix_type = 'fixe' and prix_max is not null and prix_max > prix;

update public.prestations set prix_max = null
 where prix_type <> 'fourchette' and prix_max is not null;

alter table public.prestations drop constraint if exists prestations_prix_type_check;
alter table public.prestations add constraint prestations_prix_type_check
  check (prix_type in ('fixe', 'a_partir', 'fourchette'));

alter table public.prestations drop constraint if exists prestations_prix_max_check;
alter table public.prestations add constraint prestations_prix_max_check
  check (prix_type <> 'fourchette' or (prix_max is not null and prix_max > prix));

notify pgrst, 'reload schema';

select prix_type, count(*) from public.prestations group by prix_type;
