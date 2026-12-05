# Waqqti — Module Formations (sessions)

Pour les salons qui proposent des formations (makeup, coaching, ateliers…) :
des **sessions à dates fixes** sur 1 à plusieurs jours, avec un nombre de places.
La cliente réserve **une place**, pas un créneau.

## Ce que voit chacun

**Admin (toi)** : `admin.html` → bouton **🏷 Catégories** sur le salon → coche
**Formations & Développement personnel** (تطوير الذات). Elle ne compte pas dans la
limite de catégories de la formule (un salon Solo garde sa spécialité + Formations).

**Gérante** (dashboard et appli) : nouvel onglet **🎓 Formations**, visible
uniquement si le salon a la catégorie.
- « + Nouvelle session » : titre, formatrice (ou « Tout le salon »), premier jour,
  nombre de jours, horaires, places, prix, acompte, description, programme, photo.
- Les jours de la session sont **bloqués** dans l'agenda de la formatrice : plus
  aucun RDV proposé avec elle sur ces horaires (site + appli). Les autres membres
  restent réservables. Si des RDV existent déjà, le dashboard prévient avant d'enregistrer.
- Liste des inscrites : téléphone, bouton WhatsApp, reçu d'acompte, valider / refuser /
  annuler la place.
- **Dupliquer** une session (même contenu, nouvelles dates) ou **l'annuler**
  (toutes les places sont annulées, l'agenda est libéré, bouton WhatsApp pour
  prévenir chaque inscrite).
- L'agenda du jour affiche un bandeau 🎓 pendant une formation.

**Cliente** (page du salon et appli) : section **🎓 Formations** sous les prestations,
avec les places restantes → « Réserver ma place » → nom, téléphone (WhatsApp), e-mail.
- Sans acompte : place confirmée tout de suite.
- Avec acompte (compte client obligatoire, formule Salon) : place gardée jusqu'à
  l'échéance, envoi de la photo du reçu, la gérante valide. Sans reçu à temps, la
  place est libérée automatiquement.
- Session complète : « Me prévenir » → liste d'attente existante du salon.

## Mise en ligne (dans cet ordre)

### 1. Base de données
Supabase → **SQL Editor** → colle `supabase/migration_formations.sql` → **Run**.
Sans risque à relancer. Le tableau final liste les salons qui ont déjà la catégorie.

### 2. Edge Function `formations-notify`
Avec la CLI : `supabase functions deploy formations-notify --no-verify-jwt`
(ou Supabase → Edge Functions → Deploy a new function, nom `formations-notify`,
colle `supabase/functions/formations-notify/index.ts` **et** le fichier partagé
`supabase/functions/_shared/notifications.ts`).
Aucun nouveau secret : elle utilise `WEBHOOK_SECRET`, `CRON_SECRET`, `WHATSAPP_*`,
`RESEND_API_KEY`, `MAIL_FROM` déjà définis.
**Aucun nouveau modèle Meta** : elle réutilise ceux des RDV.

### 3. Webhook des inscriptions
Supabase → **Database → Webhooks → Create a new hook** :
- Nom : `formations-notify`
- Table : `formations_inscriptions` · Événements : **Insert** + **Update**
- Type : Supabase Edge Functions → `formations-notify`, méthode POST
- Header : `x-webhook-secret` = la même valeur que `WEBHOOK_SECRET`

### 4. Rappel la veille du 1ᵉʳ jour
Supabase → **Integrations → Cron → Create job** :
- Nom : `waqqti-rappels-formations` · Planning : `0 17 * * *` (18 h en Algérie)
- Type : Supabase Edge Function → `formations-notify`, méthode POST
- Header : `x-cron-secret` = la même valeur que `CRON_SECRET`

### 5. Activer pour un salon
`admin.html` → **🏷 Catégories** → ajoute le numéro de « Formations ».

## Notes
- Pas de modèle WhatsApp d'annulation chez Meta : l'annulation part par e-mail
  (si la cliente en a laissé un) et le dashboard propose un message WhatsApp en un clic.
- Le blocage d'agenda passe par `get_creneaux_pris` (la version en base est gardée
  sous le nom `get_creneaux_pris_rdv`) et par un trigger sur `reservations` :
  même une ancienne version de l'appli ne peut pas réserver la formatrice.
