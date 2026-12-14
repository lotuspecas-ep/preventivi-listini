// Supabase Edge Function "lp-sibill" · Copia Commissioni · Sibill, fase A: collegamento e lettura (14/12/2026)
// Non emette fatture: legge quelle emesse in Sibill, le collega a clienti e documenti del tool e ne segue lo stato.
//
//   POST {azione: 'verifica'}             amministratori del team → azienda collegata, ambiente, abbonamento
//   POST {azione: 'sincronizza', dal?}    amministratori del team → legge le fatture emesse dal giorno `dal`
//                                         (predefinito: 1° gennaio dell'anno in corso) e le registra (sibill_registra)
//   POST {azione: 'xml', id}              team → testo XML della fattura (per la copia di cortesia nell'app)
//   POST webhook di Sibill                header X-Sibill-Signature (t=…, v1=HMAC-SHA256(token, t + "." + corpo))
//                                         document.updated e flow.updated → rilegge il documento e lo registra
//
// Documentazione Sibill (studiata il 14/12/2026): https://docs.sibill.com/en/api-reference
//   · base: https://integration.sibill.com (produzione) · https://integration.dev.sibill.com (prova)
//   · token Bearer di 64 caratteri, uno per azienda, non scade; company_id dell'azienda
//   · User-Agent personalizzato obbligatorio (altrimenti 403, codice 1010); circa 10 richieste al secondo (429)
//   · liste: {data: [...], page: {cursor, size}}; filtri filter[campo__op]; 25 elementi per pagina se non indicato
//   · webhook: registrazione su richiesta a Sibill; tentativi per 2 giorni ogni 3 ore; ordine non garantito; doppioni possibili
//
// Pubblicazione: Supabase → Edge Functions → Deploy a new function → Via Editor, nome "lp-sibill".
// "Verify JWT" DISATTIVATO: la chiama anche Sibill (webhook). Le azioni dell'app controllano il JWT con mio_profilo.
// Segreti: SIBILL_TOKEN, SIBILL_COMPANY_ID, SIBILL_AMBIENTE ('dev' o 'prod'; predefinito 'dev').
// Richiede la patch 3f. ALLOWED_ORIGINS (facoltativo): predefinita https://lotuspecas-ep.github.io
import { createClient } from 'npm:@supabase/supabase-js@2';

type Env = { get(k: string): string | undefined };
type Fetch = typeof fetch;
export type Profilo = { team: boolean; admin: boolean } | null;
export type Db = {
  profilo(authz: string): Promise<Profilo>;
  registra(p: Record<string, unknown>): Promise<any>;
  evento(id: string, evento: string, oggetto: string, payload: unknown): Promise<boolean>;   // false = già ricevuto
  esitoEvento(id: string, esito: string): Promise<void>;
  salvaStato(valore: Record<string, unknown>): Promise<void>;
};

export const USER_AGENT = 'LotusPecas-CopiaCommissioni/1.0';
export const BASI: Record<string, string> = { prod: 'https://integration.sibill.com', dev: 'https://integration.dev.sibill.com' };
const TIPI_FATTURA = ['INVOICE', 'CREDIT_NOTE', 'DEBIT_NOTE'];

export function chiave(env: Env, nuove: string, legacy: string): string {
  try { const j = JSON.parse(env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return env.get(legacy) || '';
}

// ---------- configurazione ----------
export type Conf = { token: string; azienda: string; ambiente: 'dev' | 'prod'; base: string };
export function conf(env: Env): Conf | null {
  const token = (env.get('SIBILL_TOKEN') || '').trim(), azienda = (env.get('SIBILL_COMPANY_ID') || '').trim();
  const ambiente = (env.get('SIBILL_AMBIENTE') || 'dev').trim() === 'prod' ? 'prod' : 'dev';
  if (!/^[0-9a-f]{64}$/i.test(token) || !azienda) return null;
  return { token, azienda, ambiente, base: BASI[ambiente] };
}

// ---------- chiamate a Sibill ----------
export class ErroreSibill extends Error {
  constructor(public stato: number, public codice: string, msg: string) { super(msg); }
}
const attesa = (ms: number) => new Promise((r) => setTimeout(r, ms));
export async function sibill(c: Conf, path: string, opz: { query?: Record<string, string>; f?: Fetch; pausa?: number } = {}): Promise<any> {
  const f = opz.f || fetch;
  const u = new URL(c.base + path);
  for (const [k, v] of Object.entries(opz.query || {})) if (v !== '' && v != null) u.searchParams.set(k, v);
  for (let tentativo = 0; ; tentativo++) {
    const r = await f(u.toString(), {
      method: 'GET',
      headers: { Authorization: 'Bearer ' + c.token, Accept: 'application/json', 'User-Agent': USER_AGENT },
      signal: AbortSignal.timeout(15000),
    });
    if (r.status === 429 && tentativo < 2) { await attesa(opz.pausa ?? 1200 * (tentativo + 1)); continue; }
    const testo = await r.text();
    let b: any = null; try { b = testo ? JSON.parse(testo) : null; } catch (_) { b = null; }
    if (!r.ok) {
      const e = b?.errors?.[0] || {};
      throw new ErroreSibill(r.status, String(e.code || 'http_' + r.status), String(e.detail || e.title || 'Sibill ha risposto ' + r.status));
    }
    return b;
  }
}

// importo Sibill {amount: "1220.50", currency: "EUR"} → centesimi, senza errori di virgola mobile
export function centesimi(m: any): number | null {
  const a = m && typeof m === 'object' ? m.amount : m;
  if (a == null || a === '') return null;
  const s = String(a).trim(), neg = s.startsWith('-'), [i, d = ''] = s.replace(/^[-+]/, '').split('.');
  if (!/^\d+$/.test(i || '0') || !/^\d*$/.test(d)) return null;
  const c = Number(i || '0') * 100 + Number((d + '00').slice(0, 2)) + (Number(d.charAt(2) || '0') >= 5 ? 1 : 0);
  return neg ? -c : c;
}
const giorno = (x: unknown) => (typeof x === 'string' && /^\d{4}-\d{2}-\d{2}/.test(x) ? x.slice(0, 10) : null);

// documento Sibill → parametri di sibill_registra (patch 3f)
export function mappa(d: any, ambiente: string): Record<string, unknown> {
  const cp = d.counterpart && typeof d.counterpart === 'object' ? d.counterpart : {};
  const flussi: any[] = Array.isArray(d.flows) ? d.flows : [];
  const aperti = flussi.filter((x) => x && x.payment_status === 'TO_PAY').map((x) => giorno(x.expected_payment_date)).filter(Boolean).sort();
  return {
    id: String(d.id), ambiente, tipo: String(d.type || ''), numero: d.number ?? null, data: giorno(d.creation_date),
    stato: String(d.status || ''), consegna: d.delivery_status ?? null, consegnata_il: giorno(d.delivery_date), formato: d.format ?? null,
    importo_c: centesimi(d.gross_amount), iva_c: centesimi(d.vat_amount), scadenza: aperti[0] || null,
    pagata: flussi.length ? flussi.every((x) => x && x.payment_status === 'PAID') : null,
    controparte: { id: cp.id ?? null, nome: cp.company_name ?? d.counterpart_name ?? null, piva: cp.vat_number ?? null, cf: cp.tax_number ?? null,
                   sdi: cp.destination_code ?? null, paese: cp.country ?? null },
    note: d.notes ?? null, testo: [d.notes, d.reasons_and_remarks].filter((x) => typeof x === 'string').join(' '),
    sibill_upd: d.updated_at ?? null,
  };
}

// legge un documento con controparte e scadenze
export async function leggiDocumento(c: Conf, id: string, f?: Fetch) {
  const b = await sibill(c, `/api/v1/companies/${encodeURIComponent(c.azienda)}/documents/${encodeURIComponent(id)}`, { query: { expand: 'counterpart,flows' }, f });
  return b?.data;
}

// legge tutte le fatture emesse dal giorno `dal`; se Sibill rifiuta i filtri, li applica qui
export async function leggiFatture(c: Conf, dal: string, f?: Fetch, maxPagine = 60): Promise<{ docs: any[]; filtri: boolean; pagine: number }> {
  const path = `/api/v1/companies/${encodeURIComponent(c.azienda)}/documents`;
  const base: Record<string, string> = { page_size: '50', expand: 'counterpart,flows' };
  const filtri: Record<string, string> = { 'filter[direction__eq]': 'ISSUED', 'filter[creation_date__gte]': dal };
  let usaFiltri = true, cursore = '', pagine = 0;
  const docs: any[] = [];
  while (pagine < maxPagine) {
    let b: any;
    try { b = await sibill(c, path, { query: { ...base, ...(usaFiltri ? filtri : {}), cursor: cursore }, f }); }
    catch (e) {
      if (usaFiltri && pagine === 0 && e instanceof ErroreSibill && (e.stato === 400 || e.stato === 422)) { usaFiltri = false; continue; }
      throw e;
    }
    pagine++;
    for (const d of (b?.data || [])) {
      if (!d || d.direction !== 'ISSUED' || !TIPI_FATTURA.includes(d.type)) continue;
      const g = giorno(d.creation_date); if (g && g < dal) continue;
      docs.push(d);
    }
    cursore = b?.page?.cursor || '';
    if (!cursore || !(b?.data || []).length) break;
  }
  return { docs, filtri: usaFiltri, pagine };
}

// ---------- firma dei webhook: X-Sibill-Signature: t=<timestamp>, v1=<hex> · HMAC-SHA256(token, t + "." + corpo) ----------
async function hmacHex(segreto: string, msg: string): Promise<string> {
  const k = await crypto.subtle.importKey('raw', new TextEncoder().encode(segreto), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const s = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(msg));
  return [...new Uint8Array(s)].map((b) => b.toString(16).padStart(2, '0')).join('');
}
function uguali(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
export async function verificaFirma(corpo: string, header: string, segreto: string, ora = Date.now(), tolleranza = 600): Promise<boolean> {
  const parti = header.split(',').map((x) => x.trim().split('='));
  const t = parti.find((p) => p[0] === 't')?.[1];
  const v1 = parti.filter((p) => p[0] === 'v1').map((p) => (p[1] || '').toLowerCase());
  if (!t || !/^\d+$/.test(t) || !v1.length) return false;
  const ts = Number(t) > 1e12 ? Number(t) / 1000 : Number(t);   // secondi o millisecondi
  if (Math.abs(ora / 1000 - ts) > tolleranza) return false;
  const atteso = await hmacHex(segreto, `${t}.${corpo}`);
  return v1.some((x) => uguali(x, atteso));
}

function inizioAnno(oggi = new Date()): string { return `${oggi.getUTCFullYear()}-01-01`; }

// ---------- gestore ----------
export function creaHandler(env: Env, db: Db, f: Fetch = fetch) {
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
    const c = conf(env);
    try {
      // --- webhook di Sibill ---
      const firma = req.headers.get('X-Sibill-Signature');
      if (firma !== null) {
        const corpo = await req.text();
        if (!c) return json({ error: 'CONFIGURAZIONE' }, 500);
        if (!(await verificaFirma(corpo, firma, c.token))) return json({ error: 'FIRMA' }, 401);
        let ev: any; try { ev = JSON.parse(corpo); } catch (_) { return json({ error: 'RICHIESTA' }, 400); }
        if (!ev?.id || !ev?.event) return json({ error: 'RICHIESTA' }, 400);
        if (ev.company_id && String(ev.company_id) !== c.azienda) return json({ error: 'AZIENDA' }, 400);
        const oggetto = ev.event === 'flow.updated' ? String(ev.data?.document_id || '') : String(ev.data?.id || '');
        const nuovo = await db.evento(String(ev.id), String(ev.event), oggetto, ev);
        if (!nuovo) return json({ ok: true, duplicato: true });
        if (!['document.updated', 'flow.updated'].includes(ev.event) || !oggetto) { await db.esitoEvento(String(ev.id), 'ignorato'); return json({ ok: true, ignorato: true }); }
        try {
          const d = await leggiDocumento(c, oggetto, f);
          if (!d || d.direction !== 'ISSUED' || !TIPI_FATTURA.includes(d.type)) { await db.esitoEvento(String(ev.id), 'non è una fattura emessa'); return json({ ok: true, ignorato: true }); }
          const r = await db.registra(mappa(d, c.ambiente));
          await db.esitoEvento(String(ev.id), r?.ignorato ? 'ignorato: ' + r.ignorato : 'registrato' + (r?.doc ? ' · ' + r.doc : ' · da collegare'));
          return json({ ok: true });
        } catch (e) {
          await db.esitoEvento(String(ev.id), 'errore: ' + String((e as Error).message || e).slice(0, 300));
          throw e;   // 500: Sibill riprova
        }
      }

      // --- azioni dell'app ---
      const authz = req.headers.get('Authorization') || '';
      const b = await req.json().catch(() => ({}));
      const azione = String(b.azione || '');
      if (!['verifica', 'sincronizza', 'xml'].includes(azione)) return json({ error: 'RICHIESTA' }, 400);
      const p = await db.profilo(authz);
      if (!p?.team) return json({ error: 'NON_AUTORIZZATO' }, 403);
      if (azione !== 'xml' && !p.admin) return json({ error: 'SOLO_AMMINISTRATORI' }, 403);
      if (!c) return json({ error: 'CONFIGURAZIONE', detail: 'Mancano SIBILL_TOKEN o SIBILL_COMPANY_ID nei segreti della funzione' }, 500);

      if (azione === 'verifica') {
        const r = await sibill(c, '/api/v1/companies', { query: { expand: 'subscriptions' }, f });
        const az = (r?.data || []).find((x: any) => String(x.id) === c.azienda);
        if (!az) return json({ error: 'AZIENDA_NON_TROVATA', detail: 'Il token non vede l\'azienda indicata in SIBILL_COMPANY_ID' }, 404);
        return json({ ok: true, ambiente: c.ambiente, azienda: { nome: az.name, piva: az.vat_number, regime: az.fiscal_regime },
                      abbonamenti: (az.subscriptions || []).map((s: any) => s.status) });
      }
      if (azione === 'sincronizza') {
        const dal = /^\d{4}-\d{2}-\d{2}$/.test(String(b.dal || '')) ? String(b.dal) : inizioAnno();
        const { docs, filtri, pagine } = await leggiFatture(c, dal, f);
        const esito = { letti: docs.length, collegati: 0, da_collegare: 0, fatture: 0, ignorati: 0, errori: [] as string[] };
        for (const d of docs) {
          try {
            const r = await db.registra(mappa(d, c.ambiente));
            if (r?.ignorato) esito.ignorati++;
            else { if (r?.doc) esito.collegati++; else esito.da_collegare++; if (r?.fattura) esito.fatture++; }
          } catch (e) { esito.errori.push(String(d.number || d.id) + ': ' + String((e as Error).message || e).slice(0, 200)); }
        }
        const stato = { ambiente: c.ambiente, ultima_sync: new Date().toISOString(), dal, pagine, filtri_sibill: filtri, ...esito, errori: esito.errori.slice(0, 20) };
        await db.salvaStato(stato);
        return json({ ok: true, ...stato });
      }
      // xml
      const id = String(b.id || '');
      if (!/^[0-9a-zA-Z-]{8,64}$/.test(id)) return json({ error: 'RICHIESTA' }, 400);
      const r = await sibill(c, `/api/v1/companies/${encodeURIComponent(c.azienda)}/documents/${encodeURIComponent(id)}/invoice`, { f });
      const url = r?.data?.xml_url;
      if (!url) return json({ error: 'XML_NON_DISPONIBILE' }, 404);
      const x = await f(url, { signal: AbortSignal.timeout(15000), headers: { 'User-Agent': USER_AGENT } });
      if (!x.ok) return json({ error: 'XML_NON_DISPONIBILE' }, 502);
      const xml = await x.text();
      if (xml.length > 5_000_000) return json({ error: 'XML_TROPPO_GRANDE' }, 413);
      return json({ ok: true, xml });
    } catch (e) {
      if (e instanceof ErroreSibill) {
        console.error('Sibill', e.stato, e.codice, e.message);
        return json({ error: 'SIBILL', stato: e.stato, codice: e.codice, detail: e.message }, 502);
      }
      console.error(e);
      return json({ error: 'ERRORE' }, 500);
    }
  };
}

// ---------- collegamento al database (service role) ----------
function dbSupabase(env: Env): Db {
  const url = env.get('SUPABASE_URL')!;
  const sb = createClient(url, chiave(env, 'SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });
  return {
    async profilo(authz) {
      if (!authz) return null;
      const u = createClient(url, chiave(env, 'SUPABASE_PUBLISHABLE_KEYS', 'SUPABASE_ANON_KEY'), { global: { headers: { Authorization: authz } }, auth: { persistSession: false } });
      const r = await u.rpc('mio_profilo');
      if (r.error || !r.data) return null;
      return { team: !!r.data.team, admin: !!r.data.admin };
    },
    async registra(p) { const r = await sb.rpc('sibill_registra', { p }); if (r.error) throw new Error(r.error.message); return r.data; },
    async evento(id, evento, oggetto, payload) {
      const r = await sb.from('sibill_eventi').insert({ id, evento, oggetto_id: oggetto || null, payload });
      if (r.error) { if ((r.error as any).code === '23505') return false; throw new Error(r.error.message); }
      return true;
    },
    async esitoEvento(id, esito) { await sb.from('sibill_eventi').update({ esito }).eq('id', id); },
    async salvaStato(valore) { await sb.from('impostazioni').upsert({ chiave: 'sibill', valore }); },
  };
}

// @ts-ignore: Deno solo nel runtime Supabase
// LP_TEST: le prove locali importano il modulo senza avviare il server
if (typeof Deno !== 'undefined' && !Deno.env.get('LP_TEST')) { const env = Deno.env; Deno.serve(creaHandler(env, dbSupabase(env))); }
