/* ============================================================
   WAQQTI — assets/config.js
   Connexion Supabase + helpers globaux (WAQQTI.*)
   Chargé sur toutes les pages qui parlent à la base.
   ============================================================ */
(function () {
  'use strict';

  /* ---------------------------------------------------------
     1. CONFIG SUPABASE
     ⚠️ Remplace SUPABASE_ANON_KEY par ta VRAIE clé "anon public"
        (Supabase → Project Settings → API → Project API keys → anon public).
        La clé anon est publique et sûre côté navigateur (protégée par les RLS).
        Ne mets JAMAIS la clé "service_role" ici.
     --------------------------------------------------------- */
  var SUPABASE_URL = 'https://zsbbemdbjoaurywkoshx.supabase.co';
  var SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InpzYmJlbWRiam9hdXJ5d2tvc2h4Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODU5MzIwNDYsImV4cCI6MjEwMTUwODA0Nn0.NcDE2hWHhtX2h-2hKe2oBv-GPQFh88N93CqMXtnTxkE';

  if (!window.supabase || !window.supabase.createClient) {
    console.error('[WAQQTI] supabase-js non chargé. Ajoute le <script> CDN AVANT config.js.');
    return;
  }

  var client = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    auth: { persistSession: true, autoRefreshToken: true }
  });

  // Déconnexion : on oublie les réservations mémorisées sur cet appareil
  // (sinon la page salon réaffiche l'ancienne confirmation au client suivant).
  function oublierReservations() {
    try {
      Object.keys(localStorage).forEach(function (k) {
        if (k.indexOf('waqqti_resa_') === 0) localStorage.removeItem(k);
      });
    } catch (e) {}
  }
  client.auth.onAuthStateChange(function (event) {
    if (event === 'SIGNED_OUT') oublierReservations();
  });

  /* ---------------------------------------------------------
     2. HELPERS
     --------------------------------------------------------- */

  // Normalise un numéro algérien pour stockage (LTR, sans espaces).
  // Accepte 0770123456, +213770123456, 0770 12 34 56 → renvoie +213770123456
  // Numéro étranger : +33… ou 0033… → +33… (jamais préfixé par +213)
  function formatPhone(raw) {
    if (!raw) return null;
    var d = String(raw).replace(/[^\d+]/g, '');
    if (d.indexOf('+213') === 0) return d;
    if (d.indexOf('00213') === 0) return '+' + d.slice(2);
    if (d.indexOf('00') === 0) return '+' + d.slice(2);        // autre pays : 0033… → +33…
    if (d.indexOf('0') === 0) return '+213' + d.slice(1);
    if (/^[567]\d{8}$/.test(d)) return '+213' + d; // sans le 0 initial
    return d;
  }

  // Version affichable : 0770 12 34 56
  function displayPhone(raw) {
    var d = formatPhone(raw);
    if (!d) return '';
    var local = d.indexOf('+213') === 0 ? '0' + d.slice(4) : d;
    return local.replace(/(\d{4})(\d{2})(\d{2})(\d{2})/, '$1 $2 $3 $4');
  }

  // Prix en dinars algériens : 2500 → "2 500 DA"
  function formatPrix(n) {
    if (n === null || n === undefined || n === '') return '—';
    return Number(n).toLocaleString('fr-DZ').replace(/ | /g, ' ') + ' DA';
  }

  /* Prix d'une prestation : 3 façons de l'afficher (colonne prix_type)
       'fixe'       → 2 500 DA
       'a_partir'   → À partir de 2 500 DA        (prix = prix de départ)
       'fourchette' → 2 000 – 3 500 DA            (prix = mini, prix_max = maxi)
     La réservation, les stats et l'acompte en % se basent toujours sur
     « prix » (le prix fixe ou le minimum). Sans prix_type (ancienne base),
     un prix_max supérieur au prix vaut fourchette. */
  function typePrix(p) {
    if (!p) return 'fixe';
    var fourchetteOk = p.prix_max != null && Number(p.prix_max) > Number(p.prix);
    if (p.prix_type === 'a_partir') return 'a_partir';
    if (p.prix_type === 'fourchette') return fourchetteOk ? 'fourchette' : 'a_partir';
    if (p.prix_type === 'fixe') return 'fixe';
    return fourchetteOk ? 'fourchette' : 'fixe';
  }
  function trPrix(k, fr) {
    if (window.WQ && WQ.t) { var v = WQ.t(k); if (v && v !== k) return v; }
    return fr;
  }
  function nombreDA(n) { return Number(n || 0).toLocaleString('fr-DZ').replace(/ | /g, ' '); }
  // Montant seul (sans la mention « à partir de ») : « 2 500 DA » ou « 2 000 – 3 500 DA »
  function montantPrestation(p) {
    if (!p) return '—';
    if (typePrix(p) === 'fourchette') return nombreDA(p.prix) + ' – ' + nombreDA(p.prix_max) + ' DA';
    return formatPrix(p.prix || 0);
  }
  // Texte complet, pour un textContent : « À partir de 2 500 DA »
  function prixPrestation(p) {
    if (typePrix(p) === 'a_partir') return trPrix('prix.a_partir', 'À partir de') + ' ' + montantPrestation(p);
    return montantPrestation(p);
  }
  // Version HTML : le montant reste lisible (LTR) même en arabe
  function prixPrestationHTML(p) {
    var m = '<bdi dir="ltr">' + montantPrestation(p) + '</bdi>';
    if (typePrix(p) === 'a_partir') return '<span class="prix-mention">' + trPrix('prix.a_partir', 'À partir de') + '</span> ' + m;
    return m;
  }

  // Temps de pose : minutes pendant lesquelles l'agenda est vraiment bloqué
  // (duree_blocage vide = toute la durée). Même règle que la base
  // (public.minutes_bloquees) : une prestation ou un RDV.
  function minutesBloquees(x) {
    var d = Number(x && x.duree_minutes) || 30;
    var b = Number(x && x.duree_blocage) || 0;
    return b >= 5 && b < d ? b : d;
  }
  // La pose s'applique-t-elle à un RDV qui commence à « HH:MM » (heure d'Algérie) ?
  // Matin = avant 12:00 (même règle que public.pose_applicable).
  function poseApplicable(periode, hhmm) {
    var p = String(hhmm || '').split(':'), m = (+p[0]) * 60 + (+p[1] || 0);
    if (periode === 'matin') return m < 720;
    if (periode === 'apres_midi') return m >= 720;
    return true;
  }
  // Minutes bloquées par un NOUVEAU RDV de cette prestation commençant à « HH:MM »
  function blocagePrestation(p, hhmm) {
    if (!p) return 30;
    var b = poseApplicable(p.pose_periode, hhmm) ? p.duree_blocage : null;
    return minutesBloquees({ duree_minutes: p.duree_minutes, duree_blocage: b });
  }
  // Limite de clientes en même temps (salons.places_pose en plus des coiffeuses
  // ou sièges) : true si un nouveau RDV [debutMs, +dureeMin] la dépasserait.
  // occupation = RDV du jour avec leur durée COMPLÈTE.
  function depasseLimite(debutMs, dureeMin, occupation, capacite, salon) {
    var fin = debutMs + (dureeMin || 30) * 60000;
    var max = capacite + ((salon && salon.places_pose != null) ? Number(salon.places_pose) : 1);
    var rows = (occupation || []).map(function (r) {
      var d = Date.parse(r.date_rdv); return [d, d + (Number(r.duree_minutes) || 30) * 60000];
    });
    var points = [debutMs].concat(rows.map(function (r) { return r[0]; })
      .filter(function (d) { return d > debutMs && d < fin; }));
    return points.some(function (t) {
      return rows.filter(function (r) { return r[0] <= t && r[1] > t; }).length + 1 > max;
    });
  }

  // Petit toast global (non bloquant)
  function toast(message, type) {
    var el = document.createElement('div');
    el.textContent = message;
    el.style.cssText =
      'position:fixed;left:50%;bottom:28px;transform:translateX(-50%);z-index:9999;' +
      'padding:12px 22px;border-radius:50px;font-family:DM Sans,sans-serif;font-size:14px;' +
      'font-weight:600;color:#fff;box-shadow:0 8px 30px rgba(0,0,0,.18);opacity:0;' +
      'transition:opacity .25s,transform .25s;background:' +
      (type === 'error' ? '#E0454C' : type === 'warn' ? '#D26F1A' : '#2D9E5F') + ';';
    document.body.appendChild(el);
    requestAnimationFrame(function () {
      el.style.opacity = '1';
      el.style.transform = 'translateX(-50%) translateY(-6px)';
    });
    setTimeout(function () {
      el.style.opacity = '0';
      el.style.transform = 'translateX(-50%)';
      setTimeout(function () { el.remove(); }, 300);
    }, type === 'error' ? 4000 : 2600);
  }

  /* ---------------------------------------------------------
     3. KILL SWITCH — vérifie l'accès d'un salon (essai expiré / désactivé)
        Double verrou : ici (UX) + RLS côté base via verifier_acces_salon().
        Renvoie { actif:boolean, raison:string, jours_restants:number|null }
     --------------------------------------------------------- */
  async function verifierAcces(salon) {
    if (!salon) return { actif: false, raison: 'introuvable', jours_restants: null };
    if (salon.actif === false) return { actif: false, raison: 'desactive', jours_restants: null };

    if (salon.formule === 'trial') {
      if (!salon.trial_end_date) return { actif: true, raison: 'essai', jours_restants: null };
      var jours = Math.ceil((new Date(salon.trial_end_date) - new Date()) / 86400000);
      if (jours <= 0) return { actif: false, raison: 'essai_expire', jours_restants: 0 };
      return { actif: true, raison: 'essai', jours_restants: jours };
    }
    // Abonné (Solo / Salon) : bloqué après l'échéance + 3 jours de grâce
    // (même règle que abonnement_a_jour() en base).
    if (salon.abonne_jusqu_au) {
      var j = joursAvantEcheance(salon.abonne_jusqu_au);
      if (j < -JOURS_GRACE) {
        return { actif: false, raison: 'abonnement_expire', jours_restants: 0, echeance: salon.abonne_jusqu_au };
      }
      return { actif: true, raison: 'abonne', jours_restants: j, echeance: salon.abonne_jusqu_au };
    }
    return { actif: true, raison: 'abonne', jours_restants: null };
  }

  // Jours entre aujourd'hui (heure d'Algérie) et une date AAAA-MM-JJ.
  // 0 = c'est aujourd'hui, négatif = dépassée.
  var JOURS_GRACE = 3;
  function joursAvantEcheance(dateISO) {
    var auj = new Date().toLocaleDateString('en-CA', { timeZone: 'Africa/Algiers' });
    return Math.round((Date.parse(dateISO) - Date.parse(auj)) / 86400000);
  }

  /* ---------------------------------------------------------
     4. FORMULES — 2 formules (miroir de limites_formule() en base,
        qui reste l'arbitre final via les triggers Supabase).
        max_agendas / quota_whatsapp : null = illimité.
        Essai (30 j pour tous, fondateurs compris) = tout débloqué.
        Les anciennes valeurs restent reconnues :
        essentielle → Solo, confort / premium → Salon.
     --------------------------------------------------------- */
  var FORMULES = {
    solo:  { code: 'solo',  nom: 'Solo',  prix: 3900, max_agendas: 2,    max_categories: 1, acompte: false, quota_whatsapp: 1500, photos: 5 },
    salon: { code: 'salon', nom: 'Salon', prix: 6900, max_agendas: null, max_categories: 3, acompte: true,  quota_whatsapp: null, photos: 15 },
    trial: { code: 'trial', nom: 'Essai', prix: 0,    max_agendas: null, max_categories: 3, acompte: true,  quota_whatsapp: null, photos: 15 }
  };
  function codeFormule(f) {
    if (f === 'solo' || f === 'essentielle') return 'solo';
    if (f === 'trial') return 'trial';
    return 'salon';
  }
  function formule(salon) {
    return FORMULES[codeFormule(salon && salon.formule)];
  }
  function dureeEssai() { return 30; } // 30 j pour tous (fondateurs : 1 mois offert)

  /* ---------------------------------------------------------
     5. ACOMPTE — calcul du montant à partir de la config prestation
        prestation.acompte_actif / acompte_type / acompte_valeur
     --------------------------------------------------------- */
  function calcAcompte(prestation, salon) {
    if (!prestation || !prestation.acompte_actif) return 0;
    if (salon && !formule(salon).acompte) return 0;   // formule Solo : pas d'acompte
    var val = Number(prestation.acompte_valeur) || 0;
    if (prestation.acompte_type === 'fixe') return Math.round(val);
    return Math.round((Number(prestation.prix) || 0) * val / 100); // pourcentage
  }

  // Libellé lisible des coordonnées de paiement d'un salon
  function ribLisible(salon) {
    if (!salon || !salon.rib_numero) return null;
    var t = salon.rib_type === 'baridimob' ? 'BaridiMob'
          : salon.rib_type === 'ccp' ? 'CCP'
          : salon.rib_type === 'rib' ? 'RIB' : 'Paiement';
    var cle = salon.rib_cle ? ' · clé ' + salon.rib_cle : '';
    return t + ' : ' + salon.rib_numero + cle;
  }

  /* ---------------------------------------------------------
     6. JUSTIFICATIF — upload dans le bucket 'justificatifs'
        Chemin : {salon_id}/{reservation_id}.ext  puis attache via RPC.
        Renvoie { ok:boolean, chemin?:string, error?:string }
     --------------------------------------------------------- */
  async function uploadJustificatif(salonId, reservationId, file) {
    try {
      var ext = (file.name.split('.').pop() || 'jpg').toLowerCase();
      var chemin = salonId + '/' + reservationId + '.' + ext;
      var up = await client.storage.from('justificatifs')
        .upload(chemin, file, { upsert: true, contentType: file.type || 'image/jpeg' });
      if (up.error) return { ok: false, error: up.error.message };
      var rpc = await client.rpc('attacher_justificatif', {
        p_reservation_id: reservationId, p_chemin: chemin
      });
      if (rpc.error) return { ok: false, error: rpc.error.message };
      return { ok: true, chemin: chemin };
    } catch (e) { return { ok: false, error: String(e) }; }
  }

  // Upload d'une image publique (logo salon, photo prestation) dans le bucket 'medias'.
  // Chemin : {salon_id}/{name}-{timestamp}.ext → renvoie l'URL publique.
  async function uploadImage(salonId, name, file) {
    try {
      var ext = (file.name.split('.').pop() || 'jpg').toLowerCase();
      var chemin = salonId + '/' + name + '-' + Date.now() + '.' + ext;
      var up = await client.storage.from('medias')
        .upload(chemin, file, { upsert: true, contentType: file.type || 'image/jpeg' });
      if (up.error) return { ok: false, error: up.error.message };
      var pub = client.storage.from('medias').getPublicUrl(chemin);
      return { ok: true, url: (pub.data && pub.data.publicUrl) || null, chemin: chemin };
    } catch (e) { return { ok: false, error: String(e) }; }
  }

  // Upload d'une photo d'avis (client connecté) dans 'medias/avis/{salon_id}/…'.
  async function uploadAvisPhoto(salonId, file) {
    try {
      var ext = (file.name.split('.').pop() || 'jpg').toLowerCase();
      var chemin = 'avis/' + salonId + '/' + Date.now() + '.' + ext;
      var up = await client.storage.from('medias')
        .upload(chemin, file, { upsert: false, contentType: file.type || 'image/jpeg' });
      if (up.error) return { ok: false, error: up.error.message };
      var pub = client.storage.from('medias').getPublicUrl(chemin);
      return { ok: true, url: (pub.data && pub.data.publicUrl) || null, chemin: chemin };
    } catch (e) { return { ok: false, error: String(e) }; }
  }

  // URL signée temporaire pour afficher un justificatif (côté gérant connecté).
  async function urlSigneeJustificatif(chemin, secondes) {
    var r = await client.storage.from('justificatifs')
      .createSignedUrl(chemin, secondes || 3600);
    return r && r.data ? r.data.signedUrl : null;
  }

  /* ---------------------------------------------------------
     7. AUTH — connexion Google (OAuth) + inscription email
     --------------------------------------------------------- */
  async function loginGoogle(redirectTo) {
    return client.auth.signInWithOAuth({
      provider: 'google',
      options: { redirectTo: redirectTo || window.location.href }
    });
  }
  async function inscriptionEmail(email, password, meta) {
    // meta = { nom, prenom, telephone } → stockés dans profiles via trigger
    return client.auth.signUp({
      email: email, password: password,
      options: { data: meta || {} }
    });
  }

  /* ---------------------------------------------------------
     8. GÉOLOC — distance Haversine (km) côté navigateur
     --------------------------------------------------------- */
  function distanceKm(lat1, lon1, lat2, lon2) {
    if ([lat1, lon1, lat2, lon2].some(function (x) { return x == null; })) return null;
    var R = 6371, dLat = (lat2 - lat1) * Math.PI / 180, dLon = (lon2 - lon1) * Math.PI / 180;
    var a = Math.sin(dLat / 2) * Math.sin(dLat / 2) +
      Math.cos(lat1 * Math.PI / 180) * Math.cos(lat2 * Math.PI / 180) *
      Math.sin(dLon / 2) * Math.sin(dLon / 2);
    return R * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  }

  /* ---------------------------------------------------------
     9. EXPORT GLOBAL
     --------------------------------------------------------- */
  /* ---------------------------------------------------------
     LIEN GOOGLE MAPS d'un salon
     Priorité : lien Google Maps saisi par le gérant → coordonnées GPS →
     adresse texte (les Plus Codes « P35P+C3 Gué de Constantine » marchent).
     Renvoie null si l'adresse est vide ou trop vague (« Algérie », la seule
     wilaya…) : dans ce cas l'adresse reste du texte simple.
     --------------------------------------------------------- */
  function sansAccents(x) {
    return String(x || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase();
  }
  function mapsUrl(s) {
    if (!s) return null;
    var lien = String(s.maps_url || '').trim();
    // Seulement des liens Google Maps (pas de redirection vers n'importe quel site)
    if (/^https:\/\/((www\.)?google\.[a-z.]+\/maps|maps\.google\.[a-z.]+\/|maps\.app\.goo\.gl\/|goo\.gl\/maps\/)/i.test(lien)) return lien;
    var lat = Number(s.latitude), lng = Number(s.longitude);
    if (s.latitude != null && s.longitude != null && isFinite(lat) && isFinite(lng) &&
        Math.abs(lat) <= 90 && Math.abs(lng) <= 180 && !(lat === 0 && lng === 0)) {
      return 'https://www.google.com/maps/search/?api=1&query=' + lat + ',' + lng;
    }
    var adr = String(s.adresse || '').trim();
    var pays = /alg[eé]rie|algeria|الجزائر/i;
    var coeur = sansAccents(adr.replace(new RegExp(pays.source, 'gi'), '')).replace(/[\s,.;:\-–—\/()]+/g, ' ').trim();
    if (coeur.length < 4) return null;                                   // vide / « Algérie »
    if (s.wilaya && coeur === sansAccents(s.wilaya).replace(/[\s,.;:\-–—\/()]+/g, ' ').trim()) return null; // seulement la ville
    var q = adr;
    if (s.wilaya && coeur.indexOf(sansAccents(s.wilaya)) === -1) q += ', ' + s.wilaya;
    if (!pays.test(q)) q += ', Algérie';
    return 'https://www.google.com/maps/search/?api=1&query=' + encodeURIComponent(q);
  }

  window.WAQQTI = {
    supabase: client,
    SUPABASE_URL: SUPABASE_URL,
    formatPhone: formatPhone,
    displayPhone: displayPhone,
    formatPrix: formatPrix,
    typePrix: typePrix,
    montantPrestation: montantPrestation,
    prixPrestation: prixPrestation,
    prixPrestationHTML: prixPrestationHTML,
    minutesBloquees: minutesBloquees,
    poseApplicable: poseApplicable,
    blocagePrestation: blocagePrestation,
    depasseLimite: depasseLimite,
    toast: toast,
    verifierAcces: verifierAcces,
    joursAvantEcheance: joursAvantEcheance,
    JOURS_GRACE: JOURS_GRACE,
    calcAcompte: calcAcompte,
    FORMULES: FORMULES,
    formule: formule,
    dureeEssai: dureeEssai,
    ribLisible: ribLisible,
    uploadJustificatif: uploadJustificatif,
    uploadImage: uploadImage,
    uploadAvisPhoto: uploadAvisPhoto,
    mapsUrl: mapsUrl,
    urlSigneeJustificatif: urlSigneeJustificatif,
    loginGoogle: loginGoogle,
    inscriptionEmail: inscriptionEmail,
    distanceKm: distanceKm
  };

  document.dispatchEvent(new CustomEvent('wq:ready'));
})();
