// Supabase Edge Function "lp-email" · Copia Commissioni v4.23 (v4.32: messaggi riservati)
// Invio diretto dei messaggi del tool dalla casella info@lotuspecas.it, con il server di posta del dominio.
//
//   POST {azione: 'stato'}                                  →  {pronta, mittente, copia}: l'app mostra "Invia da info@…"
//   POST {azione: 'prova'}                                  →  email di prova a chi chiama
//   POST {azione: 'invia', a[], cc[]?, oggetto, testo,
//         allegati?[{nome, tipo, b64}], doc?, scopo?}       →  {ok, id, a, cc, copia}
//
// Regole (decise da Edoardo l'11/12/2026):
//   - mittente sempre "Lotus Pecas Italia" <info@lotuspecas.it>;
//   - "Rispondi a": chi preme Invia + info@lotuspecas.it;
//   - copia nascosta a info@lotuspecas.it di ogni invio.
// v4.32 · messaggi riservati (scopo 'assenza': richieste di ferie, permessi e comunicazioni di malattia del team):
//   - nessuna copia nascosta alla casella condivisa e "Rispondi a" solo a chi invia;
//   - nelle attività dell'utente restano destinatari e data, non l'oggetto (può contenere il motivo dell'assenza).
//   {azione: 'stato'} risponde anche {riservata: true}: l'app usa l'invio diretto per le assenze solo se lo trova.
// Solo utenti del team (is_team): i partner continuano con il proprio programma di posta.
// Limiti: 30 invii in 10 minuti per utente, 300 al giorno in tutto (public.rate_ok, patch 2s);
// 10 destinatari, 5 allegati, 8 MB di allegati. Ogni invio (riuscito o no) resta nelle attività dell'utente
// (utenti_eventi): destinatari, oggetto, nomi degli allegati, documento. Il testo non si conserva.
//
// SMTP: porta 465 con SSL (Supabase blocca in uscita le porte 25 e 587). Client SMTP interno (Deno.connectTls),
// nessuna libreria esterna. Con una porta diversa da 465 usa STARTTLS (SMTP_SSL=si per l'SSL su un'altra porta).
//
// Pubblicazione: Supabase → Edge Functions → Deploy a new function → Via Editor, nome "lp-email".
// "Verify JWT" attivo finché esistono le chiavi legacy (poi va spento: il controllo resta qui, con auth.getUser()).
// Segreto da aggiungere: SMTP_PASS (password della casella info@lotuspecas.it, la inserisce Edoardo).
// Facoltativi: SMTP_HOST (mail.lotuspecas.it), SMTP_PORT (465), SMTP_USER (info@lotuspecas.it),
// SMTP_FROM (= SMTP_USER), SMTP_NOME (Lotus Pecas Italia), SMTP_BCC (= SMTP_FROM; vuoto = nessuna copia),
// ALLOWED_ORIGINS (https://lotuspecas-ep.github.io).
import { createClient } from 'npm:@supabase/supabase-js@2';

type Env = { get(k: string): string | undefined };
export type Utente = { id: string; email: string; team: boolean };
export type Deps = {
  utente(authz: string): Promise<Utente | null>;
  rateOk(chiave: string, max: number, sec: number): Promise<boolean>;
  evento(uid: string, azione: string, da: string, dettaglio: Record<string, unknown>): Promise<void>;
  smtp(cfg: SmtpCfg, mittente: string, destinatari: string[], dati: string): Promise<string>;
};
export type SmtpCfg = { host: string; port: number; user: string; pass: string; ssl?: boolean; caCerts?: string[]; timeoutMs?: number };

export function chiave(env: Env, nuove: string, legacy: string): string {
  try { const j = JSON.parse(env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return env.get(legacy) || '';
}

// ---------- MIME ----------------------------------------------------------------
const enc = new TextEncoder();
export const EMAIL = /^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$/;
const pulito = (v: unknown, n: number) => String(v ?? '').replace(/[\r\n\t\0]+/g, ' ').trim().slice(0, n);

function b64(bytes: Uint8Array): string {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}
const righe76 = (s: string) => s.replace(/(.{76})/g, '$1\r\n').replace(/\r\n$/, '');

// quoted-printable (RFC 2045) del testo UTF-8, righe al massimo di 76 caratteri
export function qp(testo: string): string {
  const out: string[] = [];
  for (const riga of testo.replace(/\r\n?/g, '\n').split('\n')) {
    const by = enc.encode(riga);
    let cur = '';
    for (let i = 0; i < by.length; i++) {
      const b = by[i], ultimo = i === by.length - 1;
      const t = (b >= 33 && b <= 126 && b !== 61) || ((b === 32 || b === 9) && !ultimo)
        ? String.fromCharCode(b) : '=' + b.toString(16).toUpperCase().padStart(2, '0');
      if (cur.length + t.length > 75) { out.push(cur + '='); cur = ''; }
      cur += t;
    }
    out.push(cur);
  }
  return out.join('\r\n');
}

// intestazione con caratteri non ASCII: parole codificate RFC 2047 (B), spezzate senza tagliare i caratteri
export function parola(v: string): string {
  if (/^[\x20-\x7e]*$/.test(v) && !/=\?/.test(v)) return v;
  const pezzi: string[] = [];
  let cur = '', n = 0;
  for (const ch of v) {
    const l = enc.encode(ch).length;
    if (n + l > 42) { pezzi.push(cur); cur = ''; n = 0; }
    cur += ch; n += l;
  }
  if (cur) pezzi.push(cur);
  return pezzi.map((p) => '=?UTF-8?B?' + b64(enc.encode(p)) + '?=').join('\r\n ');
}
const nomeIndirizzo = (nome: string, ind: string) =>
  (/^[\x20-\x7e]*$/.test(nome) ? '"' + nome.replace(/["\\]/g, '') + '"' : parola(nome)) + ' <' + ind + '>';

// nome dell'allegato: ASCII così com'è; altrimenti RFC 2231 (filename*) più parola codificata in name (Outlook)
function nomeFile(n: string): { tipo: string; disp: string } {
  const base = pulito(n, 120).replace(/["\\/]/g, '_') || 'allegato';
  if (/^[\x20-\x7e]*$/.test(base)) return { tipo: '; name="' + base + '"', disp: '; filename="' + base + '"' };
  const star = encodeURIComponent(base).replace(/['()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
  return { tipo: '; name="' + parola(base).replace(/\r\n /g, ' ') + '"', disp: '; filename*=UTF-8\'\'' + star };
}
function dataRfc(d: Date): string { return d.toUTCString().replace(/GMT$/, '+0000'); }

export type Messaggio = {
  da: { nome: string; email: string };
  a: string[]; cc: string[]; rispondiA: string[];
  oggetto: string; testo: string;
  allegati: { nome: string; tipo: string; dati: Uint8Array }[];
  id: string; data?: Date;
};
export function mime(m: Messaggio): string {
  const h = [
    'From: ' + nomeIndirizzo(m.da.nome, m.da.email),
    'To: ' + m.a.join(', '),
    ...(m.cc.length ? ['Cc: ' + m.cc.join(', ')] : []),
    ...(m.rispondiA.length ? ['Reply-To: ' + m.rispondiA.join(', ')] : []),
    'Subject: ' + parola(m.oggetto),
    'Date: ' + dataRfc(m.data || new Date()),
    'Message-ID: ' + m.id,
    'MIME-Version: 1.0',
    'X-Mailer: Copia Commissioni (Lotus Pecas Italia)',
  ];
  const corpo = ['Content-Type: text/plain; charset=UTF-8', 'Content-Transfer-Encoding: quoted-printable', '', qp(m.testo)];
  if (!m.allegati.length) return [...h, ...corpo].join('\r\n') + '\r\n';
  const conf = 'LP-' + crypto.randomUUID().replace(/-/g, '');
  const parti = [...h, 'Content-Type: multipart/mixed; boundary="' + conf + '"', '', 'This is a multi-part message in MIME format.', '--' + conf, ...corpo];
  for (const al of m.allegati) {
    const f = nomeFile(al.nome);
    const tipo = /^[a-z]+\/[a-z0-9.+-]+$/i.test(al.tipo) ? al.tipo : 'application/octet-stream';
    parti.push('--' + conf,
      'Content-Type: ' + tipo + f.tipo,
      'Content-Disposition: attachment' + f.disp,
      'Content-Transfer-Encoding: base64', '', righe76(b64(al.dati)));
  }
  parti.push('--' + conf + '--', '');
  return parti.join('\r\n');
}

// ---------- SMTP ------------------------------------------------------------------
export class ErroreSmtp extends Error {
  constructor(public codice: string, msg: string) { super(msg); }
}
class Linee {
  private buf = new Uint8Array(0);
  private dec = new TextDecoder();
  constructor(private conn: Deno.Conn) {}
  private async riga(): Promise<string> {
    for (;;) {
      const i = this.buf.indexOf(10);
      if (i >= 0) {
        const l = this.dec.decode(this.buf.subarray(0, i)).replace(/\r$/, '');
        this.buf = this.buf.slice(i + 1);
        return l;
      }
      const pezzo = new Uint8Array(8192);
      const n = await this.conn.read(pezzo);
      if (n === null) throw new ErroreSmtp('SMTP_CONNESSIONE', 'il server ha chiuso la connessione');
      const nb = new Uint8Array(this.buf.length + n);
      nb.set(this.buf); nb.set(pezzo.subarray(0, n), this.buf.length);
      this.buf = nb;
    }
  }
  async risposta(): Promise<{ codice: number; righe: string[] }> {
    const righe: string[] = [];
    for (;;) {
      const l = await this.riga();
      righe.push(l);
      if (l.length < 4 || l[3] !== '-') return { codice: parseInt(l.slice(0, 3), 10) || 0, righe };
    }
  }
}
async function scrivi(conn: Deno.Conn, s: string) {
  const by = enc.encode(s);
  let off = 0;
  while (off < by.length) off += await conn.write(by.subarray(off));
}

export async function smtpInvia(cfg: SmtpCfg, mittente: string, destinatari: string[], dati: string): Promise<string> {
  const tls = cfg.caCerts?.length ? { caCerts: cfg.caCerts } : {};
  const ssl = cfg.ssl ?? cfg.port === 465;
  let conn: Deno.Conn;
  let scaduto = false;
  try {
    conn = ssl
      ? await Deno.connectTls({ hostname: cfg.host, port: cfg.port, ...tls })
      : await Deno.connect({ hostname: cfg.host, port: cfg.port });
  } catch (e) {
    throw new ErroreSmtp('SMTP_CONNESSIONE', 'connessione a ' + cfg.host + ':' + cfg.port + ' non riuscita (' + ((e as Error).message || e) + ')');
  }
  const timer = setTimeout(() => { scaduto = true; try { conn.close(); } catch (_) { /* già chiusa */ } }, cfg.timeoutMs || 30000);
  try {
    let L = new Linee(conn);
    const atteso = async (cmd: string | null, ok: number[], codice: string) => {
      if (cmd !== null) await scrivi(conn, cmd + '\r\n');
      const r = await L.risposta();
      if (!ok.includes(r.codice)) throw new ErroreSmtp(codice, r.righe.join(' ').slice(0, 300));
      return r;
    };
    await atteso(null, [220], 'SMTP_CONNESSIONE');
    let ehlo = await atteso('EHLO lotuspecas.it', [250], 'SMTP_CONNESSIONE');
    if (!ssl) {
      if (!ehlo.righe.some((l) => /STARTTLS/i.test(l))) throw new ErroreSmtp('SMTP_CONNESSIONE', 'il server non offre STARTTLS');
      await atteso('STARTTLS', [220], 'SMTP_CONNESSIONE');
      conn = await Deno.startTls(conn, { hostname: cfg.host, ...tls });
      L = new Linee(conn);
      ehlo = await atteso('EHLO lotuspecas.it', [250], 'SMTP_CONNESSIONE');
    }
    const auth = ehlo.righe.map((l) => l.slice(4)).find((l) => /^AUTH[ =]/i.test(l)) || '';
    if (/\bPLAIN\b/i.test(auth) || !/\bLOGIN\b/i.test(auth)) {
      await atteso('AUTH PLAIN ' + b64(enc.encode('\0' + cfg.user + '\0' + cfg.pass)), [235], 'SMTP_ACCESSO');
    } else {
      await atteso('AUTH LOGIN', [334], 'SMTP_ACCESSO');
      await atteso(b64(enc.encode(cfg.user)), [334], 'SMTP_ACCESSO');
      await atteso(b64(enc.encode(cfg.pass)), [235], 'SMTP_ACCESSO');
    }
    await atteso('MAIL FROM:<' + mittente + '>', [250], 'SMTP_RIFIUTATO');
    for (const d of destinatari) await atteso('RCPT TO:<' + d + '>', [250, 251], 'SMTP_DESTINATARIO');
    await atteso('DATA', [354], 'SMTP_RIFIUTATO');
    const corpo = (dati.startsWith('.') ? '.' : '') + dati.replace(/\r\n\./g, '\r\n..');
    const fine = await atteso(corpo + (corpo.endsWith('\r\n') ? '' : '\r\n') + '.', [250], 'SMTP_RIFIUTATO');
    try { await scrivi(conn, 'QUIT\r\n'); await L.risposta(); } catch (_) { /* il messaggio è già accettato */ }
    return fine.righe.join(' ').slice(4, 200);
  } catch (e) {
    if (scaduto) throw new ErroreSmtp('SMTP_TEMPO', 'il server di posta non ha risposto in tempo');
    if (e instanceof ErroreSmtp) throw e;
    throw new ErroreSmtp('SMTP_CONNESSIONE', String((e as Error).message || e).slice(0, 300));
  } finally {
    clearTimeout(timer);
    try { conn!.close(); } catch (_) { /* già chiusa */ }
  }
}

// ---------- richiesta ----------------------------------------------------------------
const STATI: Record<string, number> = {
  SMTP_ACCESSO: 502, SMTP_DESTINATARIO: 502, SMTP_RIFIUTATO: 502, SMTP_CONNESSIONE: 502, SMTP_TEMPO: 504,
};
const MAX_DEST = 10, MAX_ALL = 5, MAX_BYTE = 8 * 1024 * 1024;

function indirizzi(v: unknown): string[] | null {
  const lista = (Array.isArray(v) ? v : String(v ?? '').split(/[,;\s]+/)).map((x) => String(x).trim().toLowerCase()).filter(Boolean);
  if (lista.some((x) => x.length > 200 || !EMAIL.test(x))) return null;
  return [...new Set(lista)];
}

export function creaHandler(env: Env, deps: Deps) {
  const ammesse = (env.get('ALLOWED_ORIGINS') || 'https://lotuspecas-ep.github.io').split(',').map((x) => x.trim().replace(/\/$/, '')).filter(Boolean);
  const cfg = () => {
    const user = (env.get('SMTP_USER') || 'info@lotuspecas.it').trim();
    const from = (env.get('SMTP_FROM') || user).trim();
    const bcc = env.get('SMTP_BCC');
    return {
      host: (env.get('SMTP_HOST') || 'mail.lotuspecas.it').trim(),
      port: parseInt(env.get('SMTP_PORT') || '465', 10) || 465,
      ssl: env.get('SMTP_SSL') ? env.get('SMTP_SSL') !== 'no' : undefined,
      user, pass: env.get('SMTP_PASS') || '', from,
      nome: (env.get('SMTP_NOME') || 'Lotus Pecas Italia').trim(),
      copia: (bcc === undefined ? from : bcc).trim().toLowerCase(),
      caCerts: env.get('SMTP_CA') ? [env.get('SMTP_CA')!] : undefined,
    };
  };
  return async function handler(req: Request): Promise<Response> {
    const o = req.headers.get('Origin') || '';
    const CORS: Record<string, string> = {
      'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
      'Access-Control-Allow-Methods': 'POST, OPTIONS',
      'Vary': 'Origin',
    };
    if (ammesse.includes(o.replace(/\/$/, ''))) CORS['Access-Control-Allow-Origin'] = o;
    const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
    if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
    if (req.method !== 'POST') return json({ error: 'METODO' }, 405);

    const me = await deps.utente(req.headers.get('Authorization') || '').catch(() => null);
    if (!me) return json({ error: 'NON_AUTENTICATO' }, 401);
    if (!me.team) return json({ error: 'SOLO_TEAM' }, 403);

    let b: Record<string, unknown>;
    try { b = await req.json(); } catch (_) { return json({ error: 'RICHIESTA' }, 400); }
    const azione = String(b.azione || '');
    const c = cfg();

    if (azione === 'stato') return json({ pronta: !!c.pass, mittente: c.from, nome: c.nome, copia: c.copia || null, server: c.host + ':' + c.port, riservata: true });
    if (azione !== 'invia' && azione !== 'prova') return json({ error: 'AZIONE' }, 400);
    if (!c.pass) return json({ error: 'NON_CONFIGURATA' }, 503);

    // contenuto
    const chi = me.email.toLowerCase();
    let a: string[] | null, cc: string[] | null, oggetto: string, testo: string;
    const allegati: Messaggio['allegati'] = [];
    if (azione === 'prova') {
      a = [chi]; cc = [];
      oggetto = 'Prova invio email · Copia Commissioni';
      testo = 'Questa è un\'email di prova inviata da Copia Commissioni.\n\nSe la stai leggendo, l\'invio diretto da ' + c.from +
        ' funziona: mittente ' + c.nome + ' <' + c.from + '>, risposte a ' + chi + (chi !== c.from ? ' e ' + c.from : '') +
        (c.copia ? ', copia nascosta a ' + c.copia : '') + '.\n\nRichiesta da ' + chi + ' il ' +
        new Date().toLocaleString('it-IT', { timeZone: 'Europe/Rome' }) + '.\n\nLotus Pecas Italia';
    } else {
      a = indirizzi(b.a); cc = indirizzi(b.cc);
      oggetto = pulito(b.oggetto, 200);
      testo = String(b.testo ?? '').slice(0, 50000);
      if (!a || !a.length || !cc || a.length + cc.length > MAX_DEST) return json({ error: 'DESTINATARI' }, 400);
      cc = cc.filter((x) => !a!.includes(x));
      if (!oggetto) return json({ error: 'OGGETTO' }, 400);
      if (!testo.trim()) return json({ error: 'TESTO' }, 400);
      const al = Array.isArray(b.allegati) ? b.allegati as Record<string, unknown>[] : [];
      if (al.length > MAX_ALL) return json({ error: 'ALLEGATI' }, 400);
      let tot = 0;
      for (const x of al) {
        let dati: Uint8Array;
        try { dati = Uint8Array.from(atob(String(x.b64 || '').replace(/\s+/g, '')), (ch) => ch.charCodeAt(0)); } catch (_) { return json({ error: 'ALLEGATI' }, 400); }
        if (!dati.length) return json({ error: 'ALLEGATI' }, 400);
        tot += dati.length;
        if (tot > MAX_BYTE) return json({ error: 'ALLEGATI_TROPPO_GRANDI' }, 413);
        allegati.push({ nome: pulito(x.nome, 120) || 'allegato', tipo: pulito(x.tipo, 100), dati });
      }
    }

    // limiti di frequenza
    if (!(await deps.rateOk('email:u:' + me.id, 30, 600))) return json({ error: 'TROPPI_INVII' }, 429);
    if (!(await deps.rateOk('email:giorno', 300, 86400))) return json({ error: 'TROPPI_INVII_OGGI' }, 429);

    // messaggio riservato: niente casella condivisa né in copia né fra le risposte
    const riservata = azione === 'invia' && pulito(b.scopo, 40) === 'assenza';
    const rispondiA = [...new Set(riservata ? [chi] : [chi, c.from.toLowerCase()])].filter((x) => EMAIL.test(x));
    const id = '<' + crypto.randomUUID() + '@' + (c.from.split('@')[1] || 'lotuspecas.it') + '>';
    const dati = mime({ da: { nome: c.nome, email: c.from }, a, cc, rispondiA, oggetto, testo, allegati, id });
    const copia = !riservata && c.copia && EMAIL.test(c.copia) && !a.includes(c.copia) && !cc.includes(c.copia) ? c.copia : '';
    const dett: Record<string, unknown> = {
      a, cc, copia: copia || null, oggetto: riservata ? 'Richiesta di assenza' : oggetto, allegati: allegati.map((x) => x.nome), id,
      doc: b.doc ? pulito(b.doc, 64) : null, scopo: b.scopo ? pulito(b.scopo, 40) : (azione === 'prova' ? 'prova' : null),
    };
    try {
      const esito = await deps.smtp({ host: c.host, port: c.port, user: c.user, pass: c.pass, ssl: c.ssl, caCerts: c.caCerts }, c.from, [...a, ...cc, ...(copia ? [copia] : [])], dati);
      await deps.evento(me.id, 'email_inviata', chi, { ...dett, server: esito }).catch(() => {});
      return json({ ok: true, id, a, cc, copia: copia || null, mittente: c.from });
    } catch (e) {
      const cod = e instanceof ErroreSmtp ? e.codice : 'SMTP_CONNESSIONE';
      const msg = String((e as Error).message || e).replaceAll(c.pass, '***').slice(0, 300);
      console.error('lp-email', cod, msg);
      await deps.evento(me.id, 'email_non_inviata', chi, { ...dett, errore: cod, dettaglio: msg }).catch(() => {});
      return json({ error: cod, dettaglio: msg }, STATI[cod] || 502);
    }
  };
}

function depsSupabase(env: Env): Deps {
  const url = env.get('SUPABASE_URL')!;
  const anon = chiave(env, 'SUPABASE_PUBLISHABLE_KEYS', 'SUPABASE_ANON_KEY');
  const admin = createClient(url, chiave(env, 'SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });
  return {
    async utente(authz) {
      if (!/^Bearer\s+\S+/.test(authz)) return null;
      const asUser = createClient(url, anon, { global: { headers: { Authorization: authz } }, auth: { persistSession: false } });
      const { data } = await asUser.auth.getUser();
      if (!data?.user?.email) return null;
      const t = await asUser.rpc('is_team');
      return { id: data.user.id, email: data.user.email, team: !t.error && t.data === true };
    },
    async rateOk(k, max, sec) {
      const r = await admin.rpc('rate_ok', { p_chiave: k, p_max: max, p_sec: sec });
      if (r.error) { console.error('rate_ok', r.error.message); return true; }
      return r.data !== false;
    },
    async evento(uid, azione, da, dettaglio) {
      const r = await admin.from('utenti_eventi').insert({ user_id: uid, azione, da, dettaglio });
      if (r.error) console.error('utenti_eventi', r.error.message);
    },
    smtp: smtpInvia,
  };
}

// LP_TEST: le prove locali importano il modulo senza avviare il server
// @ts-ignore: Deno solo nel runtime Supabase
if (typeof Deno !== 'undefined' && !Deno.env.get('LP_TEST')) { const env = Deno.env; Deno.serve(creaHandler(env, depsSupabase(env))); }
