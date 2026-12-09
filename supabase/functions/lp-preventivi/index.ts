// Supabase Edge Function "lp-preventivi" · Copia Commissioni v4.15
// Pagina del preventivo per il cliente, senza login né PIN (link dell'app con ?p=<token>).
//
//   POST {azione: 'apri', token}                      →  preventivo in sola lettura (payload senza meta né firme)
//   POST {azione: 'accetta', token, nome, hash}       →  accettazione: il preventivo passa ad "accettato" e nasce
//                                                        la bozza di ordine collegata (la completa il venditore)
//   POST {azione: 'rifiuta', token, nome?, motivo?}   →  rifiuto con motivo facoltativo
//
// Controlli nel database (patch 2x): token di 48 caratteri esadecimali, revocabile; scadenza (valido_fino);
// una sola risposta; impronta della versione vista dal cliente uguale a quella inviata (HASH_DIVERSO).
// IP (x-forwarded-for) e user agent arrivano alle funzioni prev_apri e prev_cliente_esito, che li registrano
// nel preventivo e tra le attività (prev_aperto, prev_accettato, prev_rifiutato).
// Limiti di frequenza (public.rate_ok, patch 2s): 30 richieste al minuto per IP; 10 risposte in 10 minuti per link.
//
// Pubblicazione: Supabase → Edge Functions → Deploy a new function → Via Editor, nome "lp-preventivi".
// "Verify JWT" DISATTIVATO: la chiama il cliente, che non ha un account. Richiede la patch 2x.
// Segreti: nessuno da aggiungere (usa SUPABASE_URL e SUPABASE_SECRET_KEYS forniti da Supabase).
// ALLOWED_ORIGINS (facoltativo): origini ammesse, predefinita https://lotuspecas-ep.github.io
import { createClient } from 'npm:@supabase/supabase-js@2';

type Env = { get(k: string): string | undefined };
export type Db = {
  rateOk(chiave: string, max: number, sec: number): Promise<boolean>;
  apri(token: string, ip: string, ua: string): Promise<any>;
  esito(token: string, esito: string, nome: string, motivo: string, hash: string, ip: string, ua: string): Promise<any>;
};

export function chiave(env: Env, nuove: string, legacy: string): string {
  try { const j = JSON.parse(env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return env.get(legacy) || '';
}
const ipDi = (req: Request) => (req.headers.get('x-forwarded-for') || '').split(',')[0].trim() || 'ignoto';

// codici di errore del database → stato HTTP
const STATI: Record<string, number> = { LINK_NON_VALIDO: 404, SCADUTO: 410, GIA_DECISO: 409, HASH_DIVERSO: 409, NOME: 400, ESITO_NON_VALIDO: 400 };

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
      const ua = (req.headers.get('user-agent') || '').slice(0, 500);
      if (!(await db.rateOk('prev:' + ip, 30, 60))) return json({ error: 'TROPPE_RICHIESTE' }, 429);
      const b = await req.json().catch(() => ({}));
      const azione = String(b.azione || ''), token = String(b.token || '');
      if (!['apri', 'accetta', 'rifiuta'].includes(azione) || !/^[0-9a-f]{48}$/.test(token)) return json({ error: 'RICHIESTA' }, 400);
      if (azione === 'apri') {
        const r = await db.apri(token, ip, ua);
        if (!r || r.error) return json({ error: r?.error || 'LINK_NON_VALIDO' }, STATI[r?.error] || 404);
        return json(r);
      }
      if (!(await db.rateOk('prev_esito:' + token, 10, 600))) return json({ error: 'TROPPE_RICHIESTE' }, 429);
      const nome = String(b.nome || '').trim().slice(0, 200);
      const motivo = String(b.motivo || '').trim().slice(0, 1000);
      const hash = String(b.hash || '').slice(0, 200);
      const r = await db.esito(token, azione === 'accetta' ? 'accettato' : 'rifiutato', nome, motivo, hash, ip, ua);
      if (!r || r.error) return json({ error: r?.error || 'ERRORE', status: r?.status }, STATI[r?.error] || 500);
      return json({ ok: true, status: r.status });   // niente identificativi interni verso il cliente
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
    async apri(token, ip, ua) {
      const r = await sb.rpc('prev_apri', { p_token: token, p_ip: ip, p_ua: ua });
      if (r.error) throw r.error;
      return r.data;
    },
    async esito(token, esito, nome, motivo, hash, ip, ua) {
      const r = await sb.rpc('prev_cliente_esito', { p_token: token, p_esito: esito, p_nome: nome, p_motivo: motivo, p_hash: hash, p_ip: ip, p_ua: ua });
      if (r.error) throw r.error;
      return r.data;
    },
  };
}

// LP_TEST: le prove locali importano il modulo senza avviare il server
// @ts-ignore: Deno solo nel runtime Supabase
if (typeof Deno !== 'undefined' && !Deno.env.get('LP_TEST')) { const env = Deno.env; Deno.serve(creaHandler(env, dbSupabase(env))); }
