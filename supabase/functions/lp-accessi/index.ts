// Supabase Edge Function "lp-accessi" · Copia Commissioni v4.11
// Utenti e accessi: invito di nuovi utenti (team o partner), cambio di tipologia e ruolo,
// nuova password temporanea, sospensione e riattivazione. Nessuna email automatica:
// l'app prepara l'invito (email con il link, password su un altro canale, es. WhatsApp).
// Al primo accesso l'app chiede di cambiare la password.
//
// Permessi: decide il database (patch 2l), con l'identità di chi chiama.
//   - amministratore del team: tutti gli utenti, team compreso
//   - titolare di un partner: i colleghi della propria azienda; se Premium anche la rete
// Ogni azione resta nelle attività dell'utente (utenti_eventi).
//
// Pubblicazione: Supabase → Edge Functions → lp-accessi → incolla e Deploy
// (o Deploy a new function → Via Editor, nome "lp-accessi"). "Verify JWT" attivo finché esistono le chiavi
// legacy (dopo la loro disattivazione va spento: il controllo resta qui, con auth.getUser()).
//
// v4.11 (audit sicurezza): chiavi nuove SUPABASE_SECRET_KEYS / SUPABASE_PUBLISHABLE_KEYS con ripiego sulle
// legacy; CORS solo per l'app (ALLOWED_ORIGINS facoltativo, predefinita https://lotuspecas-ep.github.io);
// password temporanee sempre con lettere e cifre (regole di Supabase: minimo 12, lettere e cifre).
//
// v4.13: azione "conferma_password" per le azioni protette (eliminazione di una voce del listino).
// Verifica la password di chi chiama con un client separato, senza toccare la sessione del browser
// (un nuovo accesso dal browser la riporterebbe ad AAL1 e la policy mfa_aal2 bloccherebbe l'app), poi
// chiude subito la sessione di verifica. Se è giusta scrive in conferme_azioni (patch 2u) una conferma
// valida 2 minuti per quello scopo; la policy restrittiva listino_elimina_conferma la richiede.
// Massimo 5 tentativi in 10 minuti per utente (rate_ok, patch 2s); ogni errore resta nelle attività.
//
// v4.13.2: azione "azzera_mfa" (telefono perso o cambiato): toglie i fattori della verifica in due passaggi
// dell'utente, che al prossimo accesso entra con la password e collega di nuovo l'app. Mai sul proprio account.
// Le azioni su un altro account (modifica, nuova password, sospensione, azzeramento) richiedono a chi le fa,
// se ha la verifica in due passaggi attiva, una sessione AAL2 (codice inserito), come la policy mfa_aal2.
import { createClient } from 'npm:@supabase/supabase-js@2';

const AMMESSE = (Deno.env.get('ALLOWED_ORIGINS') || 'https://lotuspecas-ep.github.io').split(',').map((x) => x.trim().replace(/\/$/, '')).filter(Boolean);
function corsPer(req: Request): Record<string, string> {
  const o = req.headers.get('Origin') || '';
  const h: Record<string, string> = {
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Vary': 'Origin',
  };
  if (AMMESSE.includes(o)) h['Access-Control-Allow-Origin'] = o;
  return h;
}
// chiavi nuove (dizionario JSON, voce "default"), con ripiego sulle legacy finché esistono
function chiave(nuove: string, legacy: string): string {
  try { const j = JSON.parse(Deno.env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return Deno.env.get(legacy) || '';
}

// password leggibile: niente caratteri ambigui (0/O, 1/l/I)
function passwordTemporanea(): string {
  const a = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789';
  const r = crypto.getRandomValues(new Uint32Array(12));
  let s = '';
  for (let i = 0; i < 12; i++) s += a[r[i] % a.length];
  // almeno una lettera e una cifra (requisito "Letters and digits" di Supabase)
  if (!/[0-9]/.test(s)) s = s.slice(0, 11) + '23456789'[r[11] % 8];
  if (!/[A-Za-z]/.test(s)) s = 'K' + s.slice(1);
  return s.slice(0, 4) + '-' + s.slice(4, 8) + '-' + s.slice(8, 12);
}
const EMAIL = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
const txt = (v: unknown, n: number) => String(v ?? '').trim().slice(0, n);

Deno.serve(async (req) => {
  const CORS = corsPer(req);   // per richiesta: nessuno stato condiviso tra richieste concorrenti
  const json = (b: unknown, status = 200) =>
    new Response(JSON.stringify(b), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'METODO' }, 405);
  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    const anon = chiave('SUPABASE_PUBLISHABLE_KEYS', 'SUPABASE_ANON_KEY');
    const srv = chiave('SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY');
    const authz = req.headers.get('Authorization') || '';
    const asUser = createClient(url, anon, { global: { headers: { Authorization: authz } }, auth: { persistSession: false } });
    const admin = createClient(url, srv, { auth: { persistSession: false } });

    const { data: me } = await asUser.auth.getUser();
    if (!me?.user) return json({ error: 'NON_AUTENTICATO' }, 401);
    const chi = (me.user.email || '').toLowerCase();
    // livello della sessione di chi chiama (token già verificato da getUser)
    const aalChi = (() => {
      try {
        const p = (authz.split(' ')[1] || '').split('.')[1] || '';
        const j = JSON.parse(atob(p.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (p.length % 4)) % 4)));
        return String(j.aal || 'aal1');
      } catch (_) { return 'aal1'; }
    })();

    const b = await req.json().catch(() => ({}));
    let azione = String(b.azione || '');
    let userId: string | null = b.user_id ? String(b.user_id) : null;
    const email = String(b.email || '').trim().toLowerCase();

    const puo = async (fn: string, args: Record<string, unknown>) => {
      const { data, error } = await asUser.rpc(fn, args);
      return !error && data === true;
    };
    const evento = (uid: string, az: string, dettaglio: Record<string, unknown> = {}) =>
      admin.from('utenti_eventi').insert({ user_id: uid, azione: az, da: chi, dettaglio });

    // ---- v4.13: CONFERMA CON PASSWORD ------------------------------------------
    if (azione === 'conferma_password') {
      const scopo = txt(b.scopo, 120);
      if (!/^listino_elimina:[A-Za-z0-9_.-]{1,80}$/.test(scopo)) return json({ error: 'SCOPO' }, 400);
      const pw = String(b.password ?? '');
      if (!pw || pw.length > 200 || !me.user.email) return json({ error: 'PASSWORD_ERRATA' }, 403);
      const lim = await admin.rpc('rate_ok', { p_chiave: 'pw:' + me.user.id, p_max: 5, p_sec: 600 });
      if (!lim.error && lim.data === false) return json({ error: 'TROPPI_TENTATIVI' }, 429);
      const prova = createClient(url, anon, { auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false } });
      const r = await prova.auth.signInWithPassword({ email: me.user.email, password: pw });
      if (r.error || !r.data?.session) {
        await evento(me.user.id, 'conferma_password_errata', { scopo });
        return json({ error: 'PASSWORD_ERRATA' }, 403);
      }
      try { await prova.auth.signOut({ scope: 'local' }); } catch (_) { /* la sessione di verifica scade da sola */ }
      const ins = await admin.from('conferme_azioni').upsert({ user_id: me.user.id, scopo, at: new Date().toISOString() });
      if (ins.error) return json({ error: 'CONFERME: ' + ins.error.message }, 500);
      if (Math.random() < 0.05) await admin.from('conferme_azioni').delete().lt('at', new Date(Date.now() - 86400000).toISOString());
      return json({ ok: true, valida_sec: 120 });
    }

    // compatibilità v4.1: azioni dalla scheda partner per email
    if (!userId && email && ['reset', 'sospendi', 'riattiva', 'crea'].includes(azione)) {
      const { data: link } = await admin.from('partner_utenti').select('email,partner_id,user_id').eq('email', email).maybeSingle();
      if (!link || (b.partner_id && link.partner_id !== b.partner_id)) return json({ error: 'EMAIL_NON_ABILITATA' }, 400);
      if (azione === 'crea') {
        if (link.user_id) return json({ error: 'ACCOUNT_ESISTENTE' }, 409);
        azione = 'invita'; b.tipo = 'partner'; b.ruolo = b.ruolo || 'titolare'; b.partner_id = link.partner_id;
      } else {
        if (!link.user_id) return json({ error: 'ACCOUNT_ASSENTE' }, 404);
        userId = link.user_id;
      }
    }

    // ---- INVITO ----------------------------------------------------------
    if (azione === 'invita') {
      const tipo = b.tipo === 'team' ? 'team' : 'partner';
      const ruolo = String(b.ruolo || (tipo === 'team' ? 'commerciale' : 'operatore'));
      const partner = tipo === 'partner' ? String(b.partner_id || '') : null;
      if (!EMAIL.test(email)) return json({ error: 'EMAIL_NON_VALIDA' }, 400);
      if (!(await puo('puo_assegnare', { p_tipo: tipo, p_ruolo: ruolo, p_partner: partner }))) return json({ error: 'NON_AUTORIZZATO' }, 403);
      if (partner) {
        const { data: altro } = await admin.from('partner_utenti').select('partner_id,user_id').eq('email', email).maybeSingle();
        if (altro && altro.partner_id !== partner) return json({ error: 'EMAIL_ALTRO_PARTNER' }, 409);
        if (altro?.user_id) return json({ error: 'ACCOUNT_ESISTENTE' }, 409);
      }
      const nome = txt(b.nome, 80), cognome = txt(b.cognome, 80), telefono = txt(b.telefono, 40);
      const lingua = ['it', 'en', 'tr', 'de'].includes(b.lingua) ? b.lingua : 'it';
      const pw = passwordTemporanea();
      const r = await admin.auth.admin.createUser({
        email, password: pw, email_confirm: true,
        user_metadata: { cambio_password: true, nome, cognome },
        app_metadata: { role: tipo === 'team' ? 'team' : 'partner' },
      });
      if (r.error || !r.data.user) {
        const m = r.error?.message || '';
        return json({ error: /already|registered|exists/i.test(m) ? 'ACCOUNT_ESISTENTE' : (m || 'CREAZIONE') }, 409);
      }
      const uid = r.data.user.id;
      await admin.from('utenti_profilo').upsert({ user_id: uid, email, tipo, ruolo, nome, cognome, telefono, lingua, created_email: chi, updated_email: chi });
      if (partner) await admin.from('partner_utenti').upsert({ email, partner_id: partner, user_id: uid, created_email: chi });
      await evento(uid, 'account_creato', { tipo, ruolo, partner });
      return json({ ok: true, user_id: uid, email, password: pw });
    }

    if (!userId) return json({ error: 'UTENTE' }, 400);
    if (!(await puo('puo_gestire_utente', { p_user: userId }))) return json({ error: 'NON_AUTORIZZATO' }, 403);
    const g = await admin.auth.admin.getUserById(userId);
    if (g.error || !g.data.user) return json({ error: 'ACCOUNT_ASSENTE' }, 404);
    const u = g.data.user;
    const uEmail = (u.email || '').toLowerCase();
    if (aalChi !== 'aal2') {
      const { data: fm } = await admin.auth.admin.mfa.listFactors({ userId: me.user.id });
      if ((fm?.factors || []).some((f) => f.status === 'verified')) return json({ error: 'SERVE_AAL2' }, 403);
    }

    // ---- v4.13.2: AZZERA LA VERIFICA IN DUE PASSAGGI ----------------------------
    if (azione === 'azzera_mfa') {
      if (userId === me.user.id) return json({ error: 'NON_SU_SE_STESSI' }, 400);
      const { data: lf, error: le } = await admin.auth.admin.mfa.listFactors({ userId });
      if (le) return json({ error: le.message }, 400);
      let n = 0;
      for (const f of lf?.factors || []) {
        const { error: de } = await admin.auth.admin.mfa.deleteFactor({ id: f.id, userId });
        if (de) return json({ error: de.message }, 400);
        if (f.status === 'verified') n++;
      }
      await evento(userId, 'mfa_azzerata', { fattori: n });
      return json({ ok: true, email: uEmail, rimossi: n });
    }

    // ---- TIPOLOGIA E RUOLO -------------------------------------------------
    if (azione === 'modifica') {
      const tipo = b.tipo === 'team' ? 'team' : 'partner';
      const ruolo = String(b.ruolo || '');
      const partner = tipo === 'partner' ? String(b.partner_id || '') : null;
      if (!(await puo('puo_assegnare', { p_tipo: tipo, p_ruolo: ruolo, p_partner: partner }))) return json({ error: 'NON_AUTORIZZATO' }, 403);
      if (partner) {
        const { data: altro } = await admin.from('partner_utenti').select('partner_id,user_id').eq('email', uEmail).maybeSingle();
        if (altro && altro.user_id && altro.user_id !== userId) return json({ error: 'EMAIL_ALTRO_PARTNER' }, 409);
      }
      const { data: prima } = await admin.from('utenti_profilo').select('tipo,ruolo').eq('user_id', userId).maybeSingle();
      const { data: pl } = await admin.from('partner_utenti').select('partner_id').eq('user_id', userId).maybeSingle();
      // il profilo cambia per primo: il database toglie subito i permessi, anche prima del nuovo token
      await admin.from('utenti_profilo').upsert({ user_id: userId, email: uEmail, tipo, ruolo, updated_email: chi, updated_at: new Date().toISOString() });
      await admin.from('partner_utenti').delete().eq('user_id', userId);
      if (partner) await admin.from('partner_utenti').upsert({ email: uEmail, partner_id: partner, user_id: userId, created_email: chi });
      const r = await admin.auth.admin.updateUserById(userId, { app_metadata: { ...(u.app_metadata || {}), role: tipo === 'team' ? 'team' : 'partner' } });
      if (r.error) return json({ error: r.error.message }, 400);
      await evento(userId, 'permessi_modificati', { prima: { ...(prima || {}), partner: pl?.partner_id || null }, dopo: { tipo, ruolo, partner } });
      return json({ ok: true });
    }

    if (azione === 'reset') {
      const pw = passwordTemporanea();
      const r = await admin.auth.admin.updateUserById(userId, {
        password: pw, user_metadata: { ...(u.user_metadata || {}), cambio_password: true },
      });
      if (r.error) return json({ error: r.error.message }, 400);
      await evento(userId, 'password_reimpostata');
      return json({ ok: true, email: uEmail, password: pw });
    }

    if (azione === 'sospendi' || azione === 'riattiva') {
      const sosp = azione === 'sospendi';
      await admin.from('utenti_profilo').update({ sospeso: sosp, updated_email: chi, updated_at: new Date().toISOString() }).eq('user_id', userId);
      const r = await admin.auth.admin.updateUserById(userId, { ban_duration: sosp ? '876000h' : 'none' });
      if (r.error) return json({ error: r.error.message }, 400);
      await evento(userId, sosp ? 'sospeso' : 'riattivato');
      return json({ ok: true, email: uEmail, sospeso: sosp });
    }

    return json({ error: 'AZIONE' }, 400);
  } catch (e) {
    return json({ error: String((e as Error)?.message || e) }, 500);
  }
});
