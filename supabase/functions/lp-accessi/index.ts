// Supabase Edge Function "lp-accessi" · Copia Commissioni v4.35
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
//
// v4.26.2 (14/12/2026): link con &lingua= (pagina di accesso nella lingua dell'utente); lingua anche in
// user_metadata.lingua (per il modello Supabase "Password dimenticata"); azione 'lingua' {user_id} che la riallinea.
//
// v4.26.1 (14/12/2026, decisione di Edoardo): l'invito parte dal tool, da info@lotuspecas.it, con lo stesso server
// e gli stessi segreti di lp-email (SMTP_PASS ecc.). L'email contiene un link per scegliere la password (link di
// recupero di Supabase, valido quanto "Email OTP expiration": 24 ore dal 14/12), mai la password.
// Il link porta all'app (?accesso=…): il codice si usa solo quando l'utente preme "Continua", così i controlli
// antivirus della posta che aprono i link non lo consumano. Un nuovo invio rende inutilizzabile il link precedente.
// La password temporanea resta (si può mandare su WhatsApp) e non cambia con il rinvio.
//   - 'invita': crea l'account e invia l'invito (b.invia === false per non inviarlo).
//   - 'invia_invito' {user_id}: invia (o rinvia) il link; per chi è già entrato vale come "scegli una nuova password".
//   - 'segna' {user_id, cosa}: registra nelle attività dell'utente cosa è stato mandato a mano
//     (password su WhatsApp, password copiata, invito preparato nel programma di posta).
// Niente copia nascosta a info@ (conterrebbe un link d'accesso valido): l'invio resta nelle attività dell'utente.
//
// v4.35 (15/12/2026, patch 3m): ruolo del team «tecnico» (lo ammette puo_assegnare); gli utenti DEL TEAM li gestisce solo
// un Super Admin (lo decide il database: puo_gestire_utente, puo_assegnare). Azione nuova 'elimina' {user_id, conferma}:
// solo Super Admin (puo_eliminare_utente), mai sé stessi, mai un altro Super Admin; «conferma» deve essere l'email
// dell'account da eliminare. Elimina l'account in Supabase Auth e poi i dati personali (_utente_elimina): documenti,
// report e registro delle attività restano. 'modifica' e 'sospendi' ora controllano l'esito della scrittura del profilo
// (il database rifiuta di togliere l'ultimo Super Admin).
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

// ---------- v4.26.1: email dell'invito (MIME e SMTP copiati da lp-email v4.23, già provati) ----------
const APP = (Deno.env.get('APP_URL') || 'https://lotuspecas-ep.github.io/preventivi-listini/').replace(/[?#].*$/, '');
export const ASSISTENZA = '+39 334 752 1694';
const enc = new TextEncoder();
export type SmtpCfg = { host: string; port: number; user: string; pass: string; ssl?: boolean; caCerts?: string[]; timeoutMs?: number };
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
      conn = await Deno.startTls(conn as Deno.TcpConn, { hostname: cfg.host, ...tls });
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


export type Invito = { nome: string; email: string; link: string; app: string; chi: string; ore: number; rinvio: boolean };
// testo dell'invito nella lingua dell'utente (it, en, de, tr): link per la password, poi indirizzo dell'app
export function testoInvito(lingua: string, v: Invito): { oggetto: string; testo: string } {
  const L: Record<string, { o: string; ciao: (n: string) => string; att: string; rin: string; p1: string; val: (h: number) => string; p2: (app: string, e: string) => string; scad: (chi: string) => string; ass: string; ok: string }> = {
    it: { o: 'Il tuo accesso a Copia Commissioni · Lotus Pecas Italia', ciao: (n) => n ? `Ciao ${n},` : 'Buongiorno,',
      att: 'è attivo il tuo accesso a Copia Commissioni di Lotus Pecas Italia.', rin: 'ecco il link per scegliere la password del tuo accesso a Copia Commissioni di Lotus Pecas Italia.',
      p1: '1. Apri questo link e premi «Continua» per scegliere la tua password:', val: (h) => `Il link vale ${h} ore e si usa una sola volta.`,
      p2: (app, e) => `2. Poi entri sempre da ${app} con la tua email (${e}) e la password che hai scelto.`,
      scad: (chi) => `Se il link è scaduto, chiedi un nuovo invito${chi ? ' a ' + chi : ''} oppure usa «Password dimenticata?» nella pagina di accesso.`,
      ass: 'Assistenza WhatsApp: ', ok: 'Lotus Pecas Italia' },
    en: { o: 'Your access to Copia Commissioni · Lotus Pecas Italia', ciao: (n) => n ? `Hi ${n},` : 'Hello,',
      att: 'Your access to Copia Commissioni by Lotus Pecas Italia is now active.', rin: 'Here is the link to choose the password for your access to Copia Commissioni by Lotus Pecas Italia.',
      p1: '1. Open this link and press "Continue" to choose your password:', val: (h) => `The link is valid for ${h} hours and can be used only once.`,
      p2: (app, e) => `2. From then on, sign in at ${app} with your email (${e}) and the password you chose.`,
      scad: (chi) => `If the link has expired, ask ${chi || 'the person who invited you'} for a new invitation or use "Forgot your password?" on the sign-in page.`,
      ass: 'WhatsApp support: ', ok: 'Lotus Pecas Italia' },
    de: { o: 'Ihr Zugang zu Copia Commissioni · Lotus Pecas Italia', ciao: (n) => n ? `Hallo ${n},` : 'Guten Tag,',
      att: 'Ihr Zugang zu Copia Commissioni von Lotus Pecas Italia ist jetzt aktiv.', rin: 'hier ist der Link, um das Passwort für Ihren Zugang zu Copia Commissioni von Lotus Pecas Italia zu wählen.',
      p1: '1. Öffnen Sie diesen Link und klicken Sie auf „Weiter“, um Ihr Passwort zu wählen:', val: (h) => `Der Link ist ${h} Stunden gültig und nur einmal verwendbar.`,
      p2: (app, e) => `2. Danach melden Sie sich immer unter ${app} mit Ihrer E-Mail (${e}) und Ihrem Passwort an.`,
      scad: (chi) => `Ist der Link abgelaufen, bitten Sie ${chi || 'die einladende Person'} um eine neue Einladung oder nutzen Sie „Passwort vergessen?“ auf der Anmeldeseite.`,
      ass: 'WhatsApp-Support: ', ok: 'Lotus Pecas Italia' },
    tr: { o: 'Copia Commissioni erişiminiz · Lotus Pecas Italia', ciao: (n) => n ? `Merhaba ${n},` : 'Merhaba,',
      att: 'Lotus Pecas Italia Copia Commissioni erişiminiz etkinleştirildi.', rin: 'Lotus Pecas Italia Copia Commissioni erişiminiz için şifre belirleme bağlantısı aşağıdadır.',
      p1: '1. Şifrenizi belirlemek için bu bağlantıyı açın ve «Devam» düğmesine basın:', val: (h) => `Bağlantı ${h} saat geçerlidir ve yalnızca bir kez kullanılabilir.`,
      p2: (app, e) => `2. Ardından her zaman ${app} adresinden e-postanız (${e}) ve belirlediğiniz şifreyle giriş yapın.`,
      scad: (chi) => `Bağlantının süresi dolduysa ${chi ? chi + ' adresinden' : 'sizi davet eden kişiden'} yeni bir davet isteyin veya giriş sayfasındaki «Şifrenizi mi unuttunuz?» seçeneğini kullanın.`,
      ass: 'WhatsApp destek: ', ok: 'Lotus Pecas Italia' },
  };
  const t = L[lingua] || L.it;
  return { oggetto: t.o, testo: [t.ciao(v.nome), '', v.rinvio ? t.rin : t.att, '', t.p1, v.link, t.val(v.ore), '', t.p2(v.app, v.email), '',
    t.scad(v.chi), t.ass + ASSISTENZA, '', t.ok].join('\n') };
}

// configurazione del server di posta: gli stessi segreti di lp-email
function smtpCfg() {
  const user = (Deno.env.get('SMTP_USER') || 'info@lotuspecas.it').trim();
  return {
    host: (Deno.env.get('SMTP_HOST') || 'mail.lotuspecas.it').trim(),
    port: parseInt(Deno.env.get('SMTP_PORT') || '465', 10) || 465,
    ssl: Deno.env.get('SMTP_SSL') ? Deno.env.get('SMTP_SSL') !== 'no' : undefined,
    user, pass: Deno.env.get('SMTP_PASS') || '', from: (Deno.env.get('SMTP_FROM') || user).trim(),
    nome: (Deno.env.get('SMTP_NOME') || 'Lotus Pecas Italia').trim(),
    caCerts: Deno.env.get('SMTP_CA') ? [Deno.env.get('SMTP_CA')!] : undefined,
  };
}
const LINGUE = ['it', 'en', 'tr', 'de'];
const ORE_LINK = Math.max(1, parseInt(Deno.env.get('INVITO_ORE') || '24', 10) || 24);

// LP_TEST: le prove locali importano il modulo senza avviare il server
if (!Deno.env.get('LP_TEST')) Deno.serve(async (req) => {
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
    // v4.26.2: lingua nei metadati dell'account (senza toccare gli altri campi)
    const linguaMeta = async (uu: { id: string; user_metadata?: Record<string, unknown> }, lingua: string) => {
      if ((uu.user_metadata || {}).lingua === lingua) return true;
      const r = await admin.auth.admin.updateUserById(uu.id, { user_metadata: { ...(uu.user_metadata || {}), lingua } });
      return !r.error;
    };

    // ---- v4.26.1: invio dell'invito (link per scegliere la password) da info@lotuspecas.it ----
    const inviaInvito = async (uid: string, uEmail: string, nome: string, lingua: string, rinvio: boolean): Promise<Record<string, unknown>> => {
      const c = smtpCfg();
      if (!c.pass) { await evento(uid, 'invito_non_inviato', { a: uEmail, errore: 'NON_CONFIGURATA' }); return { inviato: false, errore: 'NON_CONFIGURATA' }; }
      const l1 = await admin.rpc('rate_ok', { p_chiave: 'invito:' + me.user!.id, p_max: 20, p_sec: 600 });
      const l2 = await admin.rpc('rate_ok', { p_chiave: 'invito:u:' + uid, p_max: 5, p_sec: 3600 });
      if ((!l1.error && l1.data === false) || (!l2.error && l2.data === false)) return { inviato: false, errore: 'TROPPI_INVII' };
      const gl = await admin.auth.admin.generateLink({ type: 'recovery', email: uEmail, options: { redirectTo: APP } });
      const tok = (gl.data as any)?.properties?.hashed_token;
      if (gl.error || !tok) {
        await evento(uid, 'invito_non_inviato', { a: uEmail, errore: 'LINK', dettaglio: String(gl.error?.message || '').slice(0, 200) });
        return { inviato: false, errore: 'LINK' };
      }
      // v4.26.2: la lingua nel link fa aprire la pagina di accesso nella lingua dell'utente
      const link = APP + '?accesso=' + encodeURIComponent(String(tok)) + '&lingua=' + (LINGUE.includes(lingua) ? lingua : 'it');
      const t = testoInvito(lingua, { nome, email: uEmail, link, app: APP, chi, ore: ORE_LINK, rinvio });
      const id = '<' + crypto.randomUUID() + '@' + (c.from.split('@')[1] || 'lotuspecas.it') + '>';
      const rispondiA = [...new Set([chi, c.from.toLowerCase()])].filter((x) => EMAIL.test(x));
      const dati = mime({ da: { nome: c.nome, email: c.from }, a: [uEmail], cc: [], rispondiA, oggetto: t.oggetto, testo: t.testo, allegati: [], id });
      const scade = new Date(Date.now() + ORE_LINK * 3600000).toISOString();
      try {
        const esito = await smtpInvia({ host: c.host, port: c.port, user: c.user, pass: c.pass, ssl: c.ssl, caCerts: c.caCerts }, c.from, [uEmail], dati);
        await evento(uid, 'invito_inviato', { a: uEmail, rinvio, lingua, scade, id, server: esito });
        return { inviato: true, a: uEmail, mittente: c.from, scade };
      } catch (e) {
        const cod = e instanceof ErroreSmtp ? e.codice : 'SMTP_CONNESSIONE';
        const msg = String((e as Error).message || e).replaceAll(c.pass, '***').slice(0, 300);
        console.error('lp-accessi invito', cod, msg);
        await evento(uid, 'invito_non_inviato', { a: uEmail, rinvio, errore: cod, dettaglio: msg });
        return { inviato: false, errore: cod };
      }
    };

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
        user_metadata: { cambio_password: true, nome, cognome, lingua },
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
      // v4.26.1: l'invito parte subito dal tool (salvo b.invia === false)
      const invio = b.invia === false ? null : await inviaInvito(uid, email, nome, lingua, false);
      return json({ ok: true, user_id: uid, email, password: pw, invio });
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

    // ---- v4.26.2: la lingua del profilo va anche nei metadati dell'account: la usa il modello
    //      dell'email "Password dimenticata" di Supabase ({{ .Data.lingua }})
    if (azione === 'lingua') {
      const { data: pr } = await admin.from('utenti_profilo').select('lingua').eq('user_id', userId).maybeSingle();
      const lingua = LINGUE.includes(String(pr?.lingua)) ? String(pr!.lingua) : '';
      if (!lingua) return json({ error: 'PROFILO_ASSENTE' }, 404);
      const ok = await linguaMeta(u, lingua);
      return json({ ok, lingua });
    }

    // ---- v4.26.1: INVIO O RINVIO DELL'INVITO; ATTIVITÀ FATTE A MANO -------------------------
    if (azione === 'invia_invito') {
      // la sospensione è il blocco dell'account in Supabase (banned_until), come in 'sospendi'
      const bannato = !!(u as any).banned_until && new Date((u as any).banned_until).getTime() > Date.now();
      if (bannato) return json({ error: 'SOSPESO' }, 409);
      const { data: pr } = await admin.from('utenti_profilo').select('nome,lingua').eq('user_id', userId).maybeSingle();
      const nome = txt(pr?.nome || (u.user_metadata as any)?.nome, 80);
      const lingua = LINGUE.includes(String(pr?.lingua)) ? String(pr!.lingua) : 'it';
      await linguaMeta(u, lingua);
      const invio = await inviaInvito(userId, uEmail, nome, lingua, true);
      return json({ ok: !!invio.inviato, email: uEmail, invio });
    }
    if (azione === 'segna') {
      const cosa = String(b.cosa || '');
      const AZ: Record<string, string> = { whatsapp: 'password_whatsapp', password_copiata: 'password_copiata', email_app: 'invito_email_app' };
      if (!AZ[cosa]) return json({ error: 'AZIONE' }, 400);
      await evento(userId, AZ[cosa], { a: cosa === 'whatsapp' ? txt(b.a, 40) : cosa === 'email_app' ? uEmail : null });
      return json({ ok: true });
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
      const up = await admin.from('utenti_profilo').upsert({ user_id: userId, email: uEmail, tipo, ruolo, updated_email: chi, updated_at: new Date().toISOString() });
      if (up.error) return json({ error: /SUPER/.test(up.error.message || '') ? 'ULTIMO_SUPER' : (up.error.message || 'PROFILO') }, 409);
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
      return json({ ok: true, user_id: userId, email: uEmail, password: pw });
    }

    if (azione === 'sospendi' || azione === 'riattiva') {
      const sosp = azione === 'sospendi';
      const up = await admin.from('utenti_profilo').update({ sospeso: sosp, updated_email: chi, updated_at: new Date().toISOString() }).eq('user_id', userId);
      if (up.error) return json({ error: /SUPER/.test(up.error.message || '') ? 'ULTIMO_SUPER' : (up.error.message || 'PROFILO') }, 409);
      const r = await admin.auth.admin.updateUserById(userId, { ban_duration: sosp ? '876000h' : 'none' });
      if (r.error) return json({ error: r.error.message }, 400);
      await evento(userId, sosp ? 'sospeso' : 'riattivato');
      return json({ ok: true, email: uEmail, sospeso: sosp });
    }

    // ---- v4.35: ELIMINA L'ACCOUNT (solo Super Admin; irreversibile) -------------------------------
    if (azione === 'elimina') {
      if (userId === me.user.id) return json({ error: 'NON_SU_SE_STESSI' }, 400);
      if (!(await puo('puo_eliminare_utente', { p_user: userId }))) return json({ error: 'NON_AUTORIZZATO' }, 403);
      if (String(b.conferma || '').trim().toLowerCase() !== uEmail) return json({ error: 'CONFERMA' }, 400);
      const lim = await admin.rpc('rate_ok', { p_chiave: 'elimina:' + me.user.id, p_max: 10, p_sec: 3600 });
      if (!lim.error && lim.data === false) return json({ error: 'TROPPI_TENTATIVI' }, 429);
      const d = await admin.auth.admin.deleteUser(userId);
      if (d.error) return json({ error: d.error.message || 'ELIMINAZIONE' }, 400);
      const p = await admin.rpc('_utente_elimina', { p_user: userId, p_da: chi });
      if (p.error) { console.error('lp-accessi elimina, pulizia', String(p.error.message || '').slice(0, 300)); return json({ ok: true, email: uEmail, pulizia: false }); }
      return json({ ok: true, email: uEmail, pulizia: true });
    }

    return json({ error: 'AZIONE' }, 400);
  } catch (e) {
    return json({ error: String((e as Error)?.message || e) }, 500);
  }
});
