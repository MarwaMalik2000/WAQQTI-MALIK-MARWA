/* ============================================================
   WAQQTI — assets/agenda-local.js
   Agenda du gérant utilisable SANS INTERNET (coupures, semaine du bac…).

   • Copie locale de l'agenda (localStorage) : les jours déjà vus et les
     45 prochains jours, rechargés à chaque connexion.
   • RDV ajoutés hors connexion : gardés dans une file sur l'appareil,
     envoyés tout seuls au retour d'internet (même identifiant à chaque
     essai → jamais de doublon).
   • Au moment de l'envoi, l'agenda en ligne est relu : si un RDV pris en
     ligne pendant la coupure tombe sur le même créneau, le conflit est
     signalé au gérant (rien n'est supprimé automatiquement).
   • Les messages WhatsApp / e-mail ne partent qu'une fois le RDV envoyé
     (ils sont déclenchés par la base, à l'insertion).

   Dépend de : WAQQTI.supabase (config.js). Expose window.WQAgenda.
   ============================================================ */
(function () {
  'use strict';

  var P = 'wq_off:';
  var TZ = 'Africa/Algiers';
  var JOURS_AVANT = 7, JOURS_APRES = 45;   // fenêtre préchargée
  var GARDE_AVANT = 21, GARDE_APRES = 90;  // au-delà, on purge le cache

  function sb() { return window.WAQQTI && window.WAQQTI.supabase; }
  function lire(k, def) {
    try { var v = localStorage.getItem(P + k); return v ? JSON.parse(v) : def; } catch (e) { return def; }
  }
  function ecrire(k, v) {
    try { localStorage.setItem(P + k, JSON.stringify(v)); return true; } catch (e) { return false; }
  }
  function effacer(k) { try { localStorage.removeItem(P + k); } catch (e) {} }

  function uuid() {
    if (window.crypto && crypto.randomUUID) return crypto.randomUUID();
    var b = new Uint8Array(16);
    (window.crypto || window.msCrypto).getRandomValues(b);
    b[6] = (b[6] & 0x0f) | 0x40; b[8] = (b[8] & 0x3f) | 0x80;
    var h = Array.prototype.map.call(b, function (x) { return (x + 256).toString(16).slice(1); }).join('');
    return h.slice(0, 8) + '-' + h.slice(8, 12) + '-' + h.slice(12, 16) + '-' + h.slice(16, 20) + '-' + h.slice(20);
  }

  // Erreur « pas de réseau » (et non une erreur de la base) ?
  function estErreurReseau(e) {
    if (typeof navigator !== 'undefined' && navigator.onLine === false) return true;
    if (!e) return false;
    var m = String(e.message || e) + ' ' + String(e.details || '') + ' ' + String(e.name || '');
    return /hors connexion|failed to fetch|networkerror|network request failed|load failed|fetch failed|timed? ?out|aborted|err_internet|err_network|AuthRetryableFetchError/i.test(m);
  }

  /* ---- État du réseau ----
     « Connecté au wifi mais sans internet » est le cas courant pendant une
     coupure : navigator.onLine reste vrai. On se fie donc aux requêtes :
     une requête qui échoue (ou ne répond pas à temps) = hors connexion, et
     on ne réessaie plus à chaque écran (sinon chaque écran attendrait de
     longues secondes). sonder() vérifie le retour d'internet. */
  var horsLigne = false, ecouteursReseau = [];
  function estHorsLigne() { return horsLigne || (typeof navigator !== 'undefined' && navigator.onLine === false); }
  function marquerHorsLigne(v) {
    v = !!v;
    if (horsLigne === v) return;
    horsLigne = v;
    ecouteursReseau.forEach(function (fn) { try { fn(v); } catch (e) {} });
  }
  function surReseau(fn) { ecouteursReseau.push(fn); }
  // Limite d'attente d'une requête : sans réponse, on la traite comme « pas de réseau ».
  function delai(promesse, ms) {
    return Promise.race([
      Promise.resolve(promesse).catch(function (e) { return { error: e }; }),
      new Promise(function (r) { setTimeout(function () { r({ error: { message: 'timeout (pas de réponse du réseau)' } }); }, ms || 8000); })
    ]);
  }
  async function sonder() {
    var r = await delai(sb().from('salons').select('id').limit(1), 8000);
    if (!r.error) { marquerHorsLigne(false); return true; }
    if (estErreurReseau(r.error)) marquerHorsLigne(true);
    return false;
  }

  /* ---- Dates (toujours heure d'Algérie, UTC+1 sans changement d'heure) ---- */
  function ymd(d) { return new Date(d).toLocaleDateString('en-CA', { timeZone: TZ }); }
  function plusJours(j, n) { var d = new Date(j + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); }
  function debutJour(j) { return j + 'T00:00:00+01:00'; }
  function finJour(j) { return j + 'T23:59:59+01:00'; }

  /* ════════════ Cache de l'agenda ════════════ */
  function jours(salonId) { return lire(salonId + ':jours', {}); }
  function sauverJours(salonId, map) {
    var auj = ymd(new Date()), min = plusJours(auj, -GARDE_AVANT), max = plusJours(auj, GARDE_APRES);
    Object.keys(map).forEach(function (k) { if (k < min || k > max) delete map[k]; });
    if (!ecrire(salonId + ':jours', map)) {
      // Stockage plein : on garde seulement à partir d'aujourd'hui
      Object.keys(map).forEach(function (k) { if (k < auj) delete map[k]; });
      ecrire(salonId + ':jours', map);
    }
  }
  function jourCache(salonId, j) { return jours(salonId)[j] || null; }
  function majJourCache(salonId, j, modif) {
    var map = jours(salonId);
    if (!map[j]) return;
    map[j].rows = modif(map[j].rows || []);
    sauverJours(salonId, map);
  }

  // Charge un jour : réseau d'abord, copie locale si pas de connexion.
  // → { rows, at (ms), horsLigne, jamaisVu }
  async function chargerJour(salonId, j) {
    var r = estHorsLigne() ? { error: { message: 'hors connexion' } }
      : await delai(sb().from('reservations').select('*')
          .eq('salon_id', salonId).gte('date_rdv', debutJour(j)).lte('date_rdv', finJour(j))
          .order('date_rdv', { ascending: true }), 8000);
    if (!r.error) {
      marquerHorsLigne(false);
      var map = jours(salonId);
      map[j] = { rows: r.data || [], at: Date.now() };
      sauverJours(salonId, map);
      return { rows: r.data || [], at: Date.now(), horsLigne: false };
    }
    if (!estErreurReseau(r.error)) throw r.error;
    marquerHorsLigne(true);
    var c = jourCache(salonId, j);
    return { rows: c ? c.rows : [], at: c ? c.at : null, horsLigne: true, jamaisVu: !c };
  }

  // Vue Semaine : les RDV de n jours à partir de « debut » (YYYY-MM-DD), en une requête.
  // Hors connexion : la copie de chaque jour gardée sur l'appareil.
  // Renvoie { jours: { 'YYYY-MM-DD': [rdv…] }, horsLigne, at, manquants }.
  async function chargerPeriode(salonId, debut, n) {
    n = n || 7;
    var fin = plusJours(debut, n - 1), liste = [], j;
    for (j = debut; j <= fin; j = plusJours(j, 1)) liste.push(j);
    var r = estHorsLigne() ? { error: { message: 'hors connexion' } }
      : await delai(sb().from('reservations').select('*')
          .eq('salon_id', salonId).gte('date_rdv', debutJour(debut)).lte('date_rdv', finJour(fin))
          .order('date_rdv', { ascending: true }).limit(5000), 10000);
    var res = { jours: {}, horsLigne: false, at: Date.now(), manquants: 0 };
    liste.forEach(function (k) { res.jours[k] = []; });
    if (!r.error) {
      marquerHorsLigne(false);
      (r.data || []).forEach(function (x) { var k = ymd(x.date_rdv); if (res.jours[k]) res.jours[k].push(x); });
      var map = jours(salonId), now = Date.now();
      liste.forEach(function (k) { map[k] = { rows: res.jours[k], at: now }; });
      sauverJours(salonId, map);
      return res;
    }
    if (!estErreurReseau(r.error)) throw r.error;
    marquerHorsLigne(true);
    res.horsLigne = true; res.at = null;
    liste.forEach(function (k) {
      var c = jourCache(salonId, k);
      if (!c) { res.manquants++; return; }
      res.jours[k] = c.rows || [];
      if (!res.at || c.at < res.at) res.at = c.at;
    });
    return res;
  }

  // Précharge la fenêtre [J-7 ; J+45] en une requête (par pages de 1 000).
  async function precharger(salonId) {
    var auj = ymd(new Date()), de = plusJours(auj, -JOURS_AVANT), a = plusJours(auj, JOURS_APRES);
    var tout = [];
    for (var from = 0; from < 20000; from += 1000) {
      var r = await delai(sb().from('reservations').select('*')
        .eq('salon_id', salonId).gte('date_rdv', debutJour(de)).lte('date_rdv', finJour(a))
        .order('date_rdv', { ascending: true }).order('id', { ascending: true })
        .range(from, from + 999), 15000);
      if (r.error) return false;
      tout = tout.concat(r.data || []);
      if (!r.data || r.data.length < 1000) break;
    }
    var map = jours(salonId), now = Date.now();
    for (var j = de; j <= a; j = plusJours(j, 1)) map[j] = { rows: [], at: now };
    tout.forEach(function (x) { var k = ymd(x.date_rdv); if (map[k]) map[k].rows.push(x); });
    sauverJours(salonId, map);
    return true;
  }

  /* ════════════ Référentiels (salon, prestations, équipe) ════════════ */
  function sauverRef(salonId, cle, valeur) { ecrire(salonId + ':ref:' + cle, { v: valeur, at: Date.now() }); }
  function ref(salonId, cle) { var x = lire(salonId + ':ref:' + cle, null); return x ? x.v : null; }

  // Salon du gérant, pour pouvoir ouvrir l'espace sans connexion.
  function memoriserSalon(user, salon) {
    ecrire('u:' + user.id, salon);
    ecrire('dernier', { user_id: user.id, email: user.email || '', salon_id: salon.id });
  }
  function salonMemorise(userId) { return lire('u:' + userId, null); }
  function oublierDernier() { effacer('dernier'); }

  // Utilisateur de la dernière session, si le navigateur garde encore sa
  // session Supabase (le gérant ne s'est pas déconnecté).
  function utilisateurHorsLigne() {
    var d = lire('dernier', null);
    if (!d) return null;
    try {
      for (var i = 0; i < localStorage.length; i++) {
        var k = localStorage.key(i);
        if (!/^sb-.*-auth-token$/.test(k)) continue;
        var s = JSON.parse(localStorage.getItem(k) || 'null');
        var u = s && (s.user || (s.currentSession && s.currentSession.user));
        if (u && u.id === d.user_id) return { id: u.id, email: u.email || d.email };
      }
    } catch (e) {}
    return null;
  }

  /* ════════════ File d'envoi ════════════ */
  function file(salonId) { return lire(salonId + ':file', []); }
  function sauverFile(salonId, f) { ecrire(salonId + ':file', f); notifier(salonId); }
  function nbEnAttente(salonId) { return file(salonId).length; }
  // RDV pas encore envoyés pour un jour donné (affichés dans l'agenda)
  function ajoutsEnAttente(salonId, j) {
    return file(salonId).filter(function (o) { return o.op === 'ajout' && ymd(o.row.date_rdv) === j; })
      .map(function (o) {
        var r = {}; for (var k in o.row) r[k] = o.row[k];
        r._enFile = true; r._erreur = o.erreur || null;
        return r;
      });
  }

  /* ════════════ Conflits de créneau ════════════ */
  // Même règle que la réservation en ligne : un membre choisi = occupé dès
  // qu'un de ses RDV chevauche ; « peu importe » = plein quand tous les
  // sièges / membres sont pris. Salon « à la journée » : places du jour.
  // Temps de pose : seul le temps bloqué (duree_blocage) occupe l'agenda.
  function bloque(x) {
    var d = Number(x && x.duree_minutes) || 30, b = Number(x && x.duree_blocage) || 0;
    return b >= 5 && b < d ? b : d;
  }
  function conflits(row, existants, salon, nbEmployes) {
    var debut = Date.parse(row.date_rdv), fin = debut + bloque(row) * 60000;
    var autres = (existants || []).filter(function (x) {
      return x.id !== row.id && x.statut !== 'annule' && x.statut !== 'no_show';
    });
    var sieges = (salon && salon.nb_sieges) || 1;
    var cap = Math.max(1, nbEmployes ? Math.min(nbEmployes, sieges) : sieges);
    if (salon && salon.mode_reservation === 'journee') {
      var memeJour = autres.filter(function (x) { return ymd(x.date_rdv) === ymd(row.date_rdv); });
      return memeJour.length >= cap ? memeJour : [];
    }
    var chev = autres.filter(function (x) {
      var d = Date.parse(x.date_rdv), f = d + bloque(x) * 60000;
      return debut < f && fin > d;
    });
    var res = row.employe_id ? chev.filter(function (x) { return x.employe_id === row.employe_id; })
                             : (chev.length >= cap ? chev : []);
    if (res.length) return res;
    // Temps de pose : jamais plus de clientes en même temps que
    // (coiffeuses ou sièges) + salons.places_pose (même règle que la base).
    var max = (nbEmployes > 0 ? nbEmployes : sieges) + (salon && salon.places_pose != null ? Number(salon.places_pose) : 1);
    var finTot = debut + (Number(row.duree_minutes) || 30) * 60000;
    var enCours = function (t) {
      return autres.filter(function (x) {
        var d = Date.parse(x.date_rdv); return d <= t && d + (Number(x.duree_minutes) || 30) * 60000 > t;
      });
    };
    var points = [debut].concat(autres.map(function (x) { return Date.parse(x.date_rdv); })
      .filter(function (d) { return d > debut && d < finTot; }));
    for (var i = 0; i < points.length; i++) {
      var ec = enCours(points[i]);
      if (ec.length + 1 > max) return ec;
    }
    return [];
  }
  function listeConflits(salonId) { return lire(salonId + ':conflits', []); }
  function ignorerConflit(salonId, id) {
    ecrire(salonId + ':conflits', listeConflits(salonId).filter(function (c) { return c.id !== id; }));
    notifier(salonId);
  }

  /* ════════════ Écritures (en ligne, sinon mises en file) ════════════ */
  // Ajout manuel d'un RDV par le gérant (cliente qui appelle, passage…).
  // → { ok, enFile, error }
  async function creerRdv(salonId, row) {
    row.id = row.id || uuid();
    row.salon_id = salonId;
    row.source = 'pro';
    // Délai dépassé : le RDV est mis en file avec le même identifiant ; s'il
    // était en fait arrivé, l'envoi suivant le reconnaît (pas de doublon).
    var r = estHorsLigne() ? { error: { message: 'hors connexion' } }
      : await delai(sb().from('reservations').insert(row), 10000);
    if (!r.error || r.error.code === '23505') {
      marquerHorsLigne(false);
      majJourCache(salonId, ymd(row.date_rdv), function (rows) {
        return rows.filter(function (x) { return x.id !== row.id; }).concat([row])
          .sort(function (a, b) { return a.date_rdv < b.date_rdv ? -1 : 1; });
      });
      return { ok: true, enFile: false };
    }
    if (!estErreurReseau(r.error)) return { ok: false, error: r.error };
    marquerHorsLigne(true);
    var f = file(salonId);
    f.push({ op: 'ajout', id: row.id, row: row, horsLigne: true, le: new Date().toISOString() });
    sauverFile(salonId, f);
    return { ok: true, enFile: true };
  }

  // Terminer / annuler un RDV.
  async function changerStatut(salonId, id, statut) {
    var f = file(salonId);
    var enFile = f.filter(function (o) { return o.op === 'ajout' && o.id === id; })[0];
    if (enFile) {
      // RDV jamais envoyé : on le modifie (ou le retire) sur l'appareil.
      if (statut === 'annule') f = f.filter(function (o) { return o.id !== id; });
      else enFile.row.statut = statut;
      sauverFile(salonId, f);
      return { ok: true, enFile: true };
    }
    var r = estHorsLigne() ? { error: { message: 'hors connexion' } }
      : await delai(sb().from('reservations').update({ statut: statut }).eq('id', id), 10000);
    var enFileStatut = r.error && estErreurReseau(r.error);
    if (r.error && !enFileStatut) return { ok: false, error: r.error };
    marquerHorsLigne(!!enFileStatut);
    if (enFileStatut) {
      f.push({ op: 'statut', id: id, statut: statut, le: new Date().toISOString() });
      sauverFile(salonId, f);
    }
    var map = jours(salonId);
    Object.keys(map).forEach(function (k) {
      (map[k].rows || []).forEach(function (x) { if (x.id === id) x.statut = statut; });
    });
    sauverJours(salonId, map);
    return { ok: true, enFile: !!enFileStatut };
  }

  // Remet en file un RDV refusé par la base (après correction côté salon).
  function reessayer(salonId, id) {
    var f = file(salonId);
    f.forEach(function (o) { if (o.id === id) delete o.erreur; });
    sauverFile(salonId, f);
  }
  function supprimerDeLaFile(salonId, id) {
    sauverFile(salonId, file(salonId).filter(function (o) { return o.id !== id; }));
  }

  /* ════════════ Synchronisation ════════════ */
  var enCours = {};
  // → { envoyes, conflits, erreurs, reseau }
  function synchroniser(salonId, salon, nbEmployes) {
    if (enCours[salonId]) return enCours[salonId];
    enCours[salonId] = (async function () {
      var res = { envoyes: 0, conflits: 0, erreurs: 0, reseau: false };
      var ops = file(salonId);
      for (var i = 0; i < ops.length; i++) {
        var op = ops[i];
        if (op.erreur) continue; // refusé par la base : attend une action du gérant
        try {
          if (op.op === 'ajout') {
            var j = ymd(op.row.date_rdv);
            var q = await delai(sb().from('reservations')
              .select('*')
              .eq('salon_id', salonId).gte('date_rdv', debutJour(j)).lte('date_rdv', finJour(j)), 10000);
            if (q.error) { if (estErreurReseau(q.error)) { res.reseau = true; break; } throw q.error; }
            var deja = (q.data || []).some(function (x) { return x.id === op.id; });
            if (!deja) {
              var ins = await delai(sb().from('reservations').insert(op.row), 10000);
              if (ins.error && ins.error.code !== '23505') {
                if (estErreurReseau(ins.error)) { res.reseau = true; break; }
                op.erreur = ins.error.message || 'Refusé';
                res.erreurs++;
                continue;
              }
              var c = conflits(op.row, q.data, salon, nbEmployes);
              if (c.length) {
                var lc = listeConflits(salonId).filter(function (x) { return x.id !== op.id; });
                lc.push({
                  id: op.id, client_nom: op.row.client_nom, client_telephone: op.row.client_telephone,
                  date_rdv: op.row.date_rdv, prestation_nom: op.row.prestation_nom, employe_id: op.row.employe_id,
                  avec: c.map(function (x) {
                    return { id: x.id, client_nom: x.client_nom, client_telephone: x.client_telephone,
                             date_rdv: x.date_rdv, prestation_nom: x.prestation_nom, source: x.source };
                  })
                });
                ecrire(salonId + ':conflits', lc);
                res.conflits++;
              }
            }
            op._fait = true; res.envoyes++;
          } else if (op.op === 'statut') {
            var u = await delai(sb().from('reservations').update({ statut: op.statut }).eq('id', op.id), 10000);
            if (u.error) {
              if (estErreurReseau(u.error)) { res.reseau = true; break; }
              op.erreur = u.error.message || 'Refusé'; res.erreurs++; continue;
            }
            op._fait = true; res.envoyes++;
          }
        } catch (e) {
          if (estErreurReseau(e)) { res.reseau = true; break; }
          op.erreur = (e && e.message) || 'Erreur'; res.erreurs++;
        }
      }
      // Relit la file (une saisie a pu arriver pendant l'envoi) et retire les opérations faites.
      var faits = {}, erreurs = {};
      ops.forEach(function (o) { if (o._fait) faits[o.op + o.id + (o.statut || '')] = 1; if (o.erreur) erreurs[o.id] = o.erreur; });
      var reste = file(salonId).filter(function (o) { return !faits[o.op + o.id + (o.statut || '')]; });
      reste.forEach(function (o) { if (erreurs[o.id]) o.erreur = erreurs[o.id]; });
      sauverFile(salonId, reste);
      marquerHorsLigne(res.reseau);
      if (res.envoyes) { try { await precharger(salonId); } catch (e) {} }
      return res;
    })().finally(function () { delete enCours[salonId]; });
    return enCours[salonId];
  }

  /* ════════════ Abonnements (bandeau, agenda) ════════════ */
  var ecouteurs = [];
  function surChangement(fn) { ecouteurs.push(fn); }
  function notifier(salonId) { ecouteurs.forEach(function (fn) { try { fn(salonId); } catch (e) {} }); }

  window.WQAgenda = {
    uuid: uuid,
    delai: delai,
    estHorsLigne: estHorsLigne,
    marquerHorsLigne: marquerHorsLigne,
    surReseau: surReseau,
    sonder: sonder,
    ymd: ymd,
    plusJours: plusJours,
    estErreurReseau: estErreurReseau,
    chargerJour: chargerJour,
    chargerPeriode: chargerPeriode,
    jourCache: jourCache,
    precharger: precharger,
    sauverRef: sauverRef,
    ref: ref,
    memoriserSalon: memoriserSalon,
    salonMemorise: salonMemorise,
    oublierDernier: oublierDernier,
    utilisateurHorsLigne: utilisateurHorsLigne,
    file: file,
    nbEnAttente: nbEnAttente,
    ajoutsEnAttente: ajoutsEnAttente,
    conflits: conflits,
    listeConflits: listeConflits,
    ignorerConflit: ignorerConflit,
    creerRdv: creerRdv,
    changerStatut: changerStatut,
    reessayer: reessayer,
    supprimerDeLaFile: supprimerDeLaFile,
    synchroniser: synchroniser,
    surChangement: surChangement
  };
})();
