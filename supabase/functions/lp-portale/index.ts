// Supabase Edge Function "lp-portale" · Copia Commissioni v4.28 · Portale cliente
// Pagina del cliente senza login (link dell'app con #c=<token>): pagamenti, ricevute, fatture, documenti firmati, assistenza.
//
//   POST {azione: 'apri', token}                    →  dati del portale (documenti, pagamenti, rate con link, incassi,
//                                                       fatture senza PDF, contenuti dell'Assistenza)
//   POST {azione: 'evento', token, tipo, dettaglio}  →  registra un'azione del cliente (paga, ricevuta, documento, guida…)
//   POST {azione: 'copia', token, doc}              →  {url, nome}: copia firmata (PDF caricato nel tool), link valido 10 minuti
//
// Controlli nel database (patch 3g): token di 48 caratteri esadecimali, revocabile e rigenerabile dal tool; documenti
// del cliente per P.IVA o codice fiscale (link di un partner: solo i documenti di quel partner). Ogni apertura e ogni
// azione resta nello storico della scheda (portale_eventi) con IP e browser.
// Qui, prima di rispondere: IBAN del cliente (SDD, Ri.Ba.) e documento d'identità di chi ha firmato mascherati;
// dati interni del documento (meta) tolti, tranne nome e data della copia firmata.
// Limiti di frequenza (public.rate_ok, patch 2s): 60 richieste al minuto per IP; 120 azioni in 10 minuti per link.
//
// Pubblicazione: Supabase → Edge Functions → Deploy a new function → Via Editor, nome "lp-portale".
// "Verify JWT" DISATTIVATO: la chiama il cliente, che non ha un account. Richiede la patch 3g.
// Segreti: nessuno da aggiungere (usa SUPABASE_URL e SUPABASE_SECRET_KEYS forniti da Supabase).
// ALLOWED_ORIGINS (facoltativo): origini ammesse, predefinita https://lotuspecas-ep.github.io
import { createClient } from 'npm:@supabase/supabase-js@2';

type Env = { get(k: string): string | undefined };
export type Db = {
  rateOk(chiave: string, max: number, sec: number): Promise<boolean>;
  apri(token: string, ip: string, ua: string): Promise<any>;
  evento(token: string, tipo: string, dettaglio: Record<string, unknown>, ip: string, ua: string): Promise<any>;
  copia(token: string, doc: string, ip: string, ua: string): Promise<any>;
  urlFirmato(path: string, sec: number): Promise<string>;
};

export function chiave(env: Env, nuove: string, legacy: string): string {
  try { const j = JSON.parse(env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return env.get(legacy) || '';
}
const ipDi = (req: Request) => (req.headers.get('x-forwarded-for') || '').split(',')[0].trim() || 'ignoto';
const STATI: Record<string, number> = { LINK_NON_VALIDO: 404, DOCUMENTO: 404, NESSUNA_COPIA: 404, AZIONE: 400 };
const TIPI = ['paga', 'ricevuta', 'documento', 'guida', 'contatto', 'legale', 'sezione'];

/* IBAN: prime 4 e ultime 4 cifre */
export function mascheraIban(s: string): string {
  const t = String(s || '').replace(/\s+/g, '').toUpperCase();
  if (!t) return '';
  if (t.length < 9) return '••••';
  return t.slice(0, 4) + ' •••• ' + t.slice(-4);
}
/* numero di un documento d'identità: solo le ultime 3 cifre */
export function mascheraDoc(s: string): string {
  const t = String(s || '').trim();
  if (!t) return '';
  return '•••' + t.slice(-3);
}
function maschera(x: any, percorso: string[]) {
  if (!x || typeof x !== 'object') return;
  for (const k of Object.keys(x)) {
    const v = x[k], p = percorso.concat(k);
    // l'IBAN di Lotus Pecas (pay.bank) resta: serve al cliente per il bonifico
    if (typeof v === 'string' && /iban/i.test(k) && !(p[0] === 'pay' && p[1] === 'bank')) x[k] = mascheraIban(v);
    else if (typeof v === 'string' && p[0] === 'sign' && k === 'doc') x[k] = mascheraDoc(v);
    else if (v && typeof v === 'object') maschera(v, p);
  }
}
export function pulisciPayload(p: any): any {
  if (!p || typeof p !== 'object') return p;
  const o = JSON.parse(JSON.stringify(p));
  const sc = o.meta && o.meta.signedCopy;
  o.meta = sc && sc.path ? { signedCopy: { name: String(sc.name || ''), dataFirma: String(sc.dataFirma || ''), modo: String(sc.modo || ''), firmatario: String(sc.firmatario || '') } } : {};
  maschera(o, []);
  return o;
}
export function pulisci(r: any): any {
  const out = { ...r };
  out.documenti = (r.documenti || []).map((d: any) => ({ ...d, payload: pulisciPayload(d.payload) }));
  // eventi di Stripe: solo tipo e data (servono alle date dei pagamenti)
  out.pagamenti = (r.pagamenti || []).map((x: any) => ({ ...x, eventi: (x.eventi || []).map((e: any) => ({ tipo: e && e.tipo, at: e && e.at })) }));
  out.quote = (r.quote || []).map((x: any) => ({ ...x, eventi: (x.eventi || []).map((e: any) => ({ tipo: e && e.tipo, at: e && e.at })) }));
  return out;
}

export function creaHandler(env: Env, db: Db) {
  const ammesse = (env.get('ALLOWED_ORIGINS') || 'https://lotuspecas-ep.github.io').split(',').map((x) => x.trim().replace(/\/$/, '')).filter(Boolean);
  return async function handler(req: Request): Promise<Response> {
    const o = req.headers.get('Origin') || '';
    const cors: Record<string, string> = {
      'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
      'Access-Control-Allow-Methods': 'POST, OPTIONS', 'Vary': 'Origin',
    };
    if (ammesse.includes(o)) cors['Access-Control-Allow-Origin'] = o;
    const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
    if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
    if (req.method !== 'POST') return json({ error: 'METODO' }, 405);
    try {
      const ip = ipDi(req);
      const ua = (req.headers.get('user-agent') || '').slice(0, 300);
      if (!(await db.rateOk('portale:' + ip, 60, 60))) return json({ error: 'TROPPE_RICHIESTE' }, 429);
      const b = await req.json().catch(() => ({}));
      const azione = String(b.azione || ''), token = String(b.token || '');
      if (!['apri', 'evento', 'copia'].includes(azione) || !/^[0-9a-f]{48}$/.test(token)) return json({ error: 'RICHIESTA' }, 400);
      if (azione === 'apri') {
        const r = await db.apri(token, ip, ua);
        if (!r || r.error) return json({ error: r?.error || 'LINK_NON_VALIDO' }, STATI[r?.error] || 404);
        return json(pulisci(r));
      }
      if (!(await db.rateOk('portale_az:' + token, 120, 600))) return json({ error: 'TROPPE_RICHIESTE' }, 429);
      if (azione === 'evento') {
        const tipo = String(b.tipo || '');
        if (!TIPI.includes(tipo)) return json({ error: 'AZIONE' }, 400);
        const d = b.dettaglio && typeof b.dettaglio === 'object' && !Array.isArray(b.dettaglio) ? b.dettaglio : {};
        const r = await db.evento(token, tipo, d, ip, ua);
        if (!r || r.error) return json({ error: r?.error || 'ERRORE' }, STATI[r?.error] || 500);
        return json({ ok: true });
      }
      const doc = String(b.doc || '').slice(0, 100);
      const r = await db.copia(token, doc, ip, ua);
      if (!r || r.error) return json({ error: r?.error || 'ERRORE' }, STATI[r?.error] || 500);
      const url = await db.urlFirmato(String(r.path), 600);
      return json({ url, nome: r.nome });
    } catch (e) {
      console.error(e);
      return json({ error: 'ERRORE' }, 500);
    }
  };
}

function dbSupabase(env: Env): Db {
  const sb = createClient(env.get('SUPABASE_URL')!, chiave(env, 'SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });
  const rpc = async (n: string, a: Record<string, unknown>) => { const r = await sb.rpc(n, a); if (r.error) throw r.error; return r.data; };
  return {
    async rateOk(k, max, sec) {
      const r = await sb.rpc('rate_ok', { p_chiave: k, p_max: max, p_sec: sec });
      if (r.error) { console.error('rate_ok', r.error.message); return true; }
      return r.data !== false;
    },
    apri: (token, ip, ua) => rpc('portale_apri', { p_token: token, p_ip: ip, p_ua: ua }),
    evento: (token, tipo, d, ip, ua) => rpc('portale_evento', { p_token: token, p_azione: tipo, p_dett: d, p_ip: ip, p_ua: ua }),
    copia: (token, doc, ip, ua) => rpc('portale_copia', { p_token: token, p_doc: doc, p_ip: ip, p_ua: ua }),
    async urlFirmato(path, sec) {
      const r = await sb.storage.from('firmati').createSignedUrl(path, sec);
      if (r.error) throw r.error;
      return r.data.signedUrl;
    },
  };
}

// LP_TEST: le prove locali importano il modulo senza avviare il server
// @ts-ignore: Deno solo nel runtime Supabase
if (typeof Deno !== 'undefined' && !Deno.env.get('LP_TEST')) { const env = Deno.env; Deno.serve(creaHandler(env, dbSupabase(env))); }
