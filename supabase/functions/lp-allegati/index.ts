// Supabase Edge Function "lp-allegati" · Copia Commissioni v4.11
// Allegati per il cliente dalla pagina di firma, con il bucket "allegati" privato (audit sicurezza, passo 3).
//
//   POST {token, pin, path}  →  {url}  link firmato valido 10 minuti.
//
// Controlli: token + PIN come la pagina di firma (public._share_check: stessi 5 tentativi e stesso blocco),
// il file deve essere un allegato del documento del link (payload.allegati o payload.meta.docs),
// limite di 30 richieste al minuto per IP (public.rate_ok, patch 2s). Ogni apertura resta tra le attività
// del documento ("allegato_aperto"). Il team e i partner aprono gli allegati dall'app con i propri permessi
// (createSignedUrl e policy allegati_read): questa funzione serve solo al cliente senza login.
//
// Pubblicazione: Supabase → Edge Functions → Deploy a new function → Via Editor, nome "lp-allegati".
// "Verify JWT" DISATTIVATO: la chiama il cliente, che non ha un account. Richiede la patch 2s.
// Segreti: nessuno da aggiungere (usa SUPABASE_URL e SUPABASE_SECRET_KEYS forniti da Supabase).
// ALLOWED_ORIGINS (facoltativo): origini ammesse, predefinita https://lotuspecas-ep.github.io
import { createClient } from 'npm:@supabase/supabase-js@2';

type Env = { get(k: string): string | undefined };
export type Db = {
  rateOk(chiave: string, max: number, sec: number): Promise<boolean>;
  shareCheck(token: string, pin: string): Promise<any>;
  firma(path: string, sec: number): Promise<string | null>;
  evento(doc: string, dettaglio: Record<string, unknown>, ip: string): Promise<void>;
};

export function chiave(env: Env, nuove: string, legacy: string): string {
  try { const j = JSON.parse(env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return env.get(legacy) || '';
}
const ipDi = (req: Request) => (req.headers.get('x-forwarded-for') || '').split(',')[0].trim() || 'ignoto';

// percorsi ammessi: solo gli allegati del documento del link
export function percorsi(payload: any, docId: string): string[] {
  const a = Array.isArray(payload?.allegati) ? payload.allegati : [];
  const b = Array.isArray(payload?.meta?.docs) ? payload.meta.docs : [];
  return [...a, ...b].map((x: any) => String(x?.path || '')).filter((p) => p && p.startsWith(docId + '/'));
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
      if (!(await db.rateOk('all:' + ip, 30, 60))) return json({ error: 'TROPPE_RICHIESTE' }, 429);
      const b = await req.json().catch(() => ({}));
      const token = String(b.token || ''), pin = String(b.pin || ''), path = String(b.path || '');
      if (!/^[A-Za-z0-9_-]{16,128}$/.test(token) || !pin || pin.length > 20 || !path || path.length > 500) return json({ error: 'RICHIESTA' }, 400);
      const r = await db.shareCheck(token, pin);
      if (!r || r.error) return json({ error: r?.error || 'LINK_NON_VALIDO', left: r?.left }, 403);
      if (!percorsi(r.payload, String(r.id)).includes(path)) return json({ error: 'FILE_NON_DEL_DOCUMENTO' }, 404);
      const url = await db.firma(path, 600);
      if (!url) return json({ error: 'FILE_ASSENTE' }, 404);
      await db.evento(String(r.id), { file: path.split('/').pop() }, ip);
      return json({ url });
    } catch (e) {
      console.error(e);
      return json({ error: 'ERRORE' }, 500);
    }
  };
}

function dbSupabase(env: Env): Db {
  const sb = createClient(env.get('SUPABASE_URL')!, chiave(env, 'SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });
  return {
    async rateOk(k, max, sec) {
      const r = await sb.rpc('rate_ok', { p_chiave: k, p_max: max, p_sec: sec });
      if (r.error) { console.error('rate_ok', r.error.message); return true; }
      return r.data !== false;
    },
    async shareCheck(token, pin) {
      const r = await sb.rpc('_share_check', { p_token: token, p_pin: pin });
      if (r.error) throw r.error;
      return r.data;
    },
    async firma(path, sec) {
      const r = await sb.storage.from('allegati').createSignedUrl(path, sec);
      return r.error ? null : r.data?.signedUrl || null;
    },
    async evento(doc, dettaglio, ip) {
      await sb.from('doc_events').insert({ doc_id: doc, action: 'allegato_aperto', channel: 'link+pin', recipient: '', actor: 'cliente (link+PIN)', ip, detail: dettaglio });
    },
  };
}

// LP_TEST: le prove locali importano il modulo senza avviare il server
// @ts-ignore: Deno solo nel runtime Supabase
if (typeof Deno !== 'undefined' && !Deno.env.get('LP_TEST')) { const env = Deno.env; Deno.serve(creaHandler(env, dbSupabase(env))); }
