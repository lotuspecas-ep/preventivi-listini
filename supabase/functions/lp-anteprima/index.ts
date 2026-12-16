// Supabase Edge Function "lp-anteprima" · Copia Commissioni v4.37
// Anteprima dei link nelle attività del report e nei commenti: titolo, descrizione, sito e immagine della pagina.
//
//   POST {url}  →  {url, titolo, descr, sito, img}      img = percorso nel bucket "team" (anteprime/<sha256>.<ext>) oppure ''
//
// Perché serve una funzione: il browser non può leggere pagine di altri siti (CORS) e la CSP dell'app accetta immagini
// solo da Supabase. La funzione legge la pagina, prende i meta (og:, twitter:, <title>), copia l'immagine nel bucket
// privato "team" (cartella anteprime/, leggibile da tutto lo staff con la patch 3o) e l'app la mostra con un link firmato.
//
// Sicurezza: solo account del team (staff) non sospesi; 30 richieste al minuto per utente (public.rate_ok, patch 2s);
// solo http e https sulle porte 80 e 443; niente indirizzi IP privati, locali o riservati (anche dopo la risoluzione DNS
// e a ogni redirect, al massimo 4); pagina letta al massimo per 1,5 MB e 6 secondi; immagine al massimo 2 MB, solo
// JPEG, PNG, WebP e GIF. Nessun cookie, nessuna intestazione dell'utente inoltrata.
//
// Pubblicazione: Supabase → Edge Functions → Deploy a new function → Via Editor, nome "lp-anteprima".
// "Verify JWT" ATTIVO (la chiama solo l'app con l'utente collegato). Richiede la patch 3o.
// Segreti: nessuno da aggiungere (usa SUPABASE_URL e SUPABASE_SECRET_KEYS forniti da Supabase).
// ALLOWED_ORIGINS (facoltativo): origini ammesse, predefinita https://lotuspecas-ep.github.io
import { createClient } from 'npm:@supabase/supabase-js@2';

type Env = { get(k: string): string | undefined };
export type Rete = {
  fetch(url: string, init: RequestInit): Promise<Response>;
  dns(host: string): Promise<string[]>;           // indirizzi IPv4/IPv6; [] se non risolve
};
export type Db = {
  utente(jwt: string): Promise<{ id: string; staff: boolean } | null>;
  rateOk(chiave: string, max: number, sec: number): Promise<boolean>;
  salvaImmagine(path: string, dati: Uint8Array, tipo: string): Promise<boolean>;
};

export function chiave(env: Env, nuove: string, legacy: string): string {
  try { const j = JSON.parse(env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return env.get(legacy) || '';
}

// ---------- indirizzi ammessi ----------
function ip4(s: string): number[] | null {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(s); if (!m) return null;
  const p = m.slice(1).map(Number); return p.every((x) => x <= 255) ? p : null;
}
export function ipPrivato(ip: string): boolean {
  const s = ip.replace(/^\[|\]$/g, '').toLowerCase();
  const v4 = ip4(s.startsWith('::ffff:') ? s.slice(7) : s);
  if (v4) {
    const [a, b] = v4;
    return a === 0 || a === 10 || a === 127 || (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31)
      || (a === 192 && b === 168) || (a === 192 && b === 0) || (a === 198 && (b === 18 || b === 19)) || a >= 224;
  }
  if (s.includes(':')) {
    return s === '::' || s === '::1' || s.startsWith('fc') || s.startsWith('fd') || s.startsWith('fe8') || s.startsWith('fe9') || s.startsWith('fea')
      || s.startsWith('feb') || s.startsWith('ff') || s.startsWith('::ffff:') || s.startsWith('64:ff9b:') || s.startsWith('2001:db8');
  }
  return false;
}
export async function urlAmmesso(raw: string, rete: Rete): Promise<URL | null> {
  let u: URL; try { u = new URL(raw); } catch (_) { return null; }
  if (u.protocol !== 'https:' && u.protocol !== 'http:') return null;
  if (u.username || u.password) return null;
  if (u.port && u.port !== '80' && u.port !== '443') return null;
  const h = u.hostname.toLowerCase().replace(/\.$/, '');
  if (!h || h === 'localhost' || /\.(localhost|local|internal|lan|home|corp|intranet)$/.test(h) || !/[a-z0-9]/.test(h)) return null;
  if (ip4(h) || h.includes(':') || /^\d+$/.test(h) || /^0x/i.test(h)) { if (ipPrivato(h)) return null; return u; }
  if (!h.includes('.')) return null;
  const ips = await rete.dns(h).catch(() => [] as string[]);
  if (!ips.length || ips.some(ipPrivato)) return null;
  return u;
}

// ---------- lettura con limiti ----------
async function leggi(res: Response, max: number): Promise<Uint8Array | null> {
  const n = Number(res.headers.get('content-length') || '0'); if (n > max) return null;
  if (!res.body) return new Uint8Array(0);
  const r = res.body.getReader(); const parti: Uint8Array[] = []; let tot = 0;
  for (;;) { const { done, value } = await r.read(); if (done) break; tot += value.length; if (tot > max) { try { await r.cancel(); } catch (_) { /* */ } return parti.length ? concat(parti, max) : null; } parti.push(value); }
  return concat(parti, tot);
}
function concat(parti: Uint8Array[], max: number): Uint8Array {
  const out = new Uint8Array(Math.min(max, parti.reduce((a, p) => a + p.length, 0))); let o = 0;
  for (const p of parti) { const k = Math.min(p.length, out.length - o); out.set(p.subarray(0, k), o); o += k; if (o >= out.length) break; }
  return out;
}
export async function scarica(raw: string, rete: Rete, max: number, accetta: string, ms = 6000): Promise<{ url: URL; tipo: string; dati: Uint8Array } | null> {
  let url = await urlAmmesso(raw, rete); if (!url) return null;
  const fine = Date.now() + ms;
  for (let i = 0; i < 5; i++) {
    const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), Math.max(500, fine - Date.now()));
    try {
      const res = await rete.fetch(url.toString(), { redirect: 'manual', signal: ctl.signal,
        headers: { 'Accept': accetta, 'User-Agent': 'Mozilla/5.0 (compatible; LotusPecasAnteprima/1.0; +https://lotuspecas.it)', 'Accept-Language': 'it,en;q=0.8' } });
      if (res.status >= 300 && res.status < 400) {
        const loc = res.headers.get('location'); try { await res.body?.cancel(); } catch (_) { /* */ }
        if (!loc) return null; const nx = await urlAmmesso(new URL(loc, url).toString(), rete); if (!nx) return null; url = nx; continue;
      }
      if (!res.ok) { try { await res.body?.cancel(); } catch (_) { /* */ } return null; }
      const tipo = (res.headers.get('content-type') || '').toLowerCase().split(';')[0].trim();
      const dati = await leggi(res, max); if (!dati) return null;
      return { url, tipo, dati };
    } catch (_) { return null; } finally { clearTimeout(t); }
  }
  return null;
}

// ---------- meta della pagina ----------
const ENT: Record<string, string> = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', hellip: '…', ndash: '–', mdash: '—', rsquo: '’', lsquo: '‘', ldquo: '“', rdquo: '”', egrave: 'è', eacute: 'é', agrave: 'à', ograve: 'ò', ugrave: 'ù', igrave: 'ì' };
export function testo(s: string): string {
  return s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e) => {
    if (e[0] === '#') { const n = e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10); try { return n > 0 && n < 0x110000 ? String.fromCodePoint(n) : ''; } catch (_) { return ''; } }
    return ENT[e.toLowerCase()] ?? m;
  }).replace(/<[^>]*>/g, '').replace(/\s+/g, ' ').trim();
}
export function metaDi(html: string, base: URL): { titolo: string; descr: string; sito: string; img: string } {
  const testa = html.slice(0, 400000);
  const metas: Record<string, string> = {};
  for (const m of testa.matchAll(/<meta\b[^>]*>/gi)) {
    const tag = m[0]; const attr = (n: string) => { const r = new RegExp('\\b' + n + '\\s*=\\s*("([^"]*)"|\'([^\']*)\'|([^\\s>]+))', 'i').exec(tag); return r ? (r[2] ?? r[3] ?? r[4] ?? '') : ''; };
    const k = (attr('property') || attr('name') || attr('itemprop')).toLowerCase(); const v = attr('content');
    if (k && v && !(k in metas)) metas[k] = v;
  }
  const tt = /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(testa);
  const titolo = testo(metas['og:title'] || metas['twitter:title'] || (tt ? tt[1] : '') || '').slice(0, 300);
  const descr = testo(metas['og:description'] || metas['twitter:description'] || metas['description'] || '').slice(0, 600);
  const sito = testo(metas['og:site_name'] || metas['application-name'] || '').slice(0, 120) || base.hostname.replace(/^www\./, '');
  let img = metas['og:image:secure_url'] || metas['og:image'] || metas['og:image:url'] || metas['twitter:image'] || metas['twitter:image:src'] || metas['image'] || '';
  try { img = img ? new URL(testo(img), base).toString() : ''; } catch (_) { img = ''; }
  return { titolo, descr, sito, img };
}
function decodifica(dati: Uint8Array, tipoCompleto: string): string {
  const cs = (/charset=([\w-]+)/i.exec(tipoCompleto) || /<meta[^>]+charset=["']?([\w-]+)/i.exec(new TextDecoder('latin1').decode(dati.subarray(0, 4096))) || [])[1] || 'utf-8';
  try { return new TextDecoder(cs.toLowerCase()).decode(dati); } catch (_) { return new TextDecoder('utf-8').decode(dati); }
}
const IMG: Record<string, string> = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp', 'image/gif': 'gif' };
async function sha256(s: string): Promise<string> {
  const h = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s));
  return Array.from(new Uint8Array(h)).map((b) => b.toString(16).padStart(2, '0')).join('');
}

export function creaHandler(env: Env, db: Db, rete: Rete) {
  const ammesse = (env.get('ALLOWED_ORIGINS') || 'https://lotuspecas-ep.github.io').split(',').map((x) => x.trim().replace(/\/$/, '')).filter(Boolean);
  return async function handler(req: Request): Promise<Response> {
    const o = req.headers.get('Origin') || '';
    const cors: Record<string, string> = { 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS', 'Vary': 'Origin' };
    if (ammesse.includes(o)) cors['Access-Control-Allow-Origin'] = o;
    const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
    if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
    if (req.method !== 'POST') return json({ error: 'METODO' }, 405);
    try {
      const jwt = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
      const u = jwt ? await db.utente(jwt) : null;
      if (!u || !u.staff) return json({ error: 'NON_AUTORIZZATO' }, 401);
      if (!(await db.rateOk('ant:' + u.id, 30, 60))) return json({ error: 'TROPPE_RICHIESTE' }, 429);
      const b = await req.json().catch(() => ({}));
      const raw = String(b.url || '').trim();
      if (!/^https?:\/\/\S+$/i.test(raw) || raw.length > 2000) return json({ error: 'LINK_NON_VALIDO' }, 400);
      const pag = await scarica(raw, rete, 1_500_000, 'text/html,application/xhtml+xml;q=0.9,image/*;q=0.8,*/*;q=0.5');
      if (!pag) { let host = ''; try { host = new URL(raw).hostname.replace(/^www\./, ''); } catch (_) { /* */ }
        return json({ url: raw, titolo: '', descr: '', sito: host, img: '', parziale: true }); }
      let m = { titolo: '', descr: '', sito: pag.url.hostname.replace(/^www\./, ''), img: '' };
      if (IMG[pag.tipo]) m.img = pag.url.toString();
      else if (pag.tipo.includes('html') || pag.tipo === '' || pag.tipo.includes('xml')) m = metaDi(decodifica(pag.dati, pag.tipo), pag.url);
      let img = '';
      if (m.img) {
        const im = IMG[pag.tipo] && m.img === pag.url.toString() ? pag : await scarica(m.img, rete, 2_000_000, 'image/webp,image/png,image/jpeg,image/gif;q=0.9', 5000);
        const ext = im ? IMG[im.tipo] : '';
        if (im && ext && im.dati.length > 200 && im.dati.length <= 2_000_000) {
          const path = 'anteprime/' + (await sha256(m.img)) + '.' + ext;
          if (await db.salvaImmagine(path, im.dati, im.tipo)) img = path;
        }
      }
      return json({ url: pag.url.toString(), titolo: m.titolo, descr: m.descr, sito: m.sito, img });
    } catch (e) {
      console.error(e);
      return json({ error: 'ERRORE' }, 500);
    }
  };
}

function dbSupabase(env: Env): Db {
  const sb = createClient(env.get('SUPABASE_URL')!, chiave(env, 'SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });
  return {
    async utente(jwt) {
      const r = await sb.auth.getUser(jwt); const user = r.data?.user; if (r.error || !user) return null;
      if ((user.app_metadata as any)?.role !== 'team') return { id: user.id, staff: false };
      const p = await sb.from('utenti_profilo').select('tipo,sospeso').eq('user_id', user.id).maybeSingle();
      return { id: user.id, staff: !p.error && !!p.data && p.data.tipo === 'team' && !p.data.sospeso };
    },
    async rateOk(k, max, sec) {
      const r = await sb.rpc('rate_ok', { p_chiave: k, p_max: max, p_sec: sec });
      if (r.error) { console.error('rate_ok', r.error.message); return true; }
      return r.data !== false;
    },
    async salvaImmagine(path, dati, tipo) {
      const r = await sb.storage.from('team').upload(path, dati, { contentType: tipo, upsert: true, cacheControl: '604800' });
      if (r.error) { console.error('anteprima', r.error.message); return false; }
      return true;
    },
  };
}
const reteVera: Rete = {
  fetch: (u, i) => fetch(u, i),
  async dns(h) {
    // senza Deno.resolveDns restano i controlli sul nome e sugli indirizzi scritti nel link
    const D = (globalThis as any).Deno; if (!D?.resolveDns) return ['senza-dns'];
    const a = await D.resolveDns(h, 'A').catch(() => []); const b = await D.resolveDns(h, 'AAAA').catch(() => []);
    return [...a, ...b];
  },
};
if ((globalThis as any).Deno?.serve) (globalThis as any).Deno.serve(creaHandler((globalThis as any).Deno.env, dbSupabase((globalThis as any).Deno.env), reteVera));
