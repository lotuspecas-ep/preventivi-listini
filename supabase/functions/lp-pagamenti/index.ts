// Supabase Edge Function "lp-pagamenti" · Copia Commissioni v4.11 · v4.17 richieste di pagamento dirette · v4.19 link per rata
// Modulo "Pagamenti digitali (Stripe)": un solo endpoint per più usi.
//
//   GET  ?p=<token>            link di pagamento del cliente (dopo la firma). Crea al momento una
//                              Checkout Session Stripe (le sessioni scadono in 24 h, il nostro link no)
//                              e reindirizza alla pagina di pagamento Stripe.
//   POST + Stripe-Signature    webhook Stripe: aggiorna lo stato in public.pagamenti e le attività del documento.
//   POST {azione:'stato'}      dall'app (team): la funzione è configurata? test o live? webhook pronto?
//   POST {azione:'dettaglio', doc}  dall'app (team): dettaglio letto da Stripe (metodo, abbonamento,
//                              pagamenti e ricevute, link alla Dashboard). Nessun dato sensibile: carta e IBAN
//                              solo come marca/banca e ultime 4 cifre.
//   POST {azione:'chiudi', doc}     dall'app (team), v4.11: dopo un pagamento registrato fuori da Stripe
//                              (patch 2s, pagamento_registra) fa scadere la sessione Checkout ancora aperta.
//   POST {azione:'canone_fuori_stripe', doc, metodo, riferimento, data}  dall'app (team), v4.11: un canone
//                              non riuscito su Stripe è stato pagato in altro modo: la fattura aperta
//                              dell'abbonamento si segna pagata fuori Stripe (paid_out_of_band).
//
// v4.11 (audit sicurezza): chiavi nuove (SUPABASE_SECRET_KEYS / SUPABASE_PUBLISHABLE_KEYS, con ripiego
// sulle legacy), CORS solo per l'app (ALLOWED_ORIGINS, facoltativo), limite di frequenza per IP
// (rate_ok, patch 2s), timeout di 15 s verso Stripe, testo del contratto nel Checkout dei canoni.
//
// Segreti (Supabase → Edge Functions → Secrets), li inserisce un amministratore:
//   STRIPE_SECRET_KEY      sk_test_… in prova, sk_live_… in produzione
//   STRIPE_WEBHOOK_SECRET  whsec_… dell'endpoint webhook creato su Stripe
//   APP_URL (facoltativo)  pagina dell'app; predefinita https://lotuspecas-ep.github.io/preventivi-listini/
//   ALLOWED_ORIGINS (facoltativo)  origini ammesse per le chiamate dall'app, separate da virgola;
//                          predefinita https://lotuspecas-ep.github.io
//
// Pubblicazione: Edge Functions → Deploy a new function → Via Editor, nome "lp-pagamenti".
// "Verify JWT" DISATTIVATO: la chiamano il cliente (senza login) e Stripe. La sicurezza sta nel
// token casuale del pagamento (48 caratteri), nella firma dei webhook e nel controllo del team per 'stato'.
//
// v4.17 (patch 2z): il link funziona anche per le richieste di pagamento dirette (tipo 'pagamento', numero PG-)
// appena inviate, senza firma: nel Checkout il cliente accetta le condizioni generali di fornitura
// (consent_collection.terms_of_service, serve l'URL delle condizioni in Stripe → Impostazioni → Dettagli pubblici).
// L'accettazione arriva con checkout.session.completed e si registra tra le attività (condizioni_accettate).
//
// v4.19 (patch 3b): link per ogni rata. Il token può essere di un link unico (public.pagamenti) o di una
// rata (public.pagamenti_quote). La rata si paga con un Checkout mode=payment per il suo importo (meno quanto già
// coperto dagli incassi del documento); il pagamento riuscito si registra negli incassi con
// pagamento_quota_incassa (metodo 'stripe'). Nessun addebito automatico. Azioni nuove dall'app (team):
// 'chiudi_quote' (rate già coperte da pagamenti registrati a mano: la sessione aperta scade) e
// 'chiudi_sessione' (una sessione Checkout del documento da far scadere, es. link unico sostituito dalle rate).
//
// Le chiamate a Stripe usano l'API REST con fetch (nessuna libreria): più semplice da testare.
import { createClient } from 'npm:@supabase/supabase-js@2';

// CORS: solo l'app (le pagine del cliente e Stripe non ne hanno bisogno: redirect e webhook)
const CORS_BASE = {
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, stripe-signature',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Vary': 'Origin',
};
export function origini(env: { get(k: string): string | undefined }): string[] {
  return (env.get('ALLOWED_ORIGINS') || 'https://lotuspecas-ep.github.io').split(',').map((x) => x.trim().replace(/\/$/, '')).filter(Boolean);
}
export function conCors(res: Response, origin: string | null, ammesse: string[]): Response {
  for (const [k, v] of Object.entries(CORS_BASE)) res.headers.set(k, v);
  if (origin && ammesse.includes(origin)) res.headers.set('Access-Control-Allow-Origin', origin);
  return res;
}
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { 'Content-Type': 'application/json' } });
const redirect = (to: string) => new Response(null, { status: 303, headers: { Location: to } });
// chiavi nuove (dizionario JSON, voce "default"), con ripiego sulle legacy finché esistono
export function chiave(env: { get(k: string): string | undefined }, nuove: string, legacy: string): string {
  try { const j = JSON.parse(env.get(nuove) || '{}'); const k = j.default || Object.values(j)[0]; if (k) return String(k); } catch (_) { /* ripiego */ }
  return env.get(legacy) || '';
}
export const ipDi = (req: Request) => (req.headers.get('x-forwarded-for') || '').split(',')[0].trim() || 'ignoto';

type Env = { get(k: string): string | undefined };
type Db = {
  pagamento(by: { token?: string; doc?: string; sub?: string; pi?: string }): Promise<any | null>;
  quota(by: { token?: string; doc?: string; quota?: number; pi?: string }): Promise<any | null>;
  quote(doc: string): Promise<any[]>;
  aggiornaQuota(doc: string, quota: number, patch: Record<string, unknown>): Promise<void>;
  incassato(doc: string): Promise<number>;
  quotaIncassa(doc: string, quota: number, importo: number, data: string, riferimento: string, metodo: string): Promise<void>;
  documento(id: string): Promise<any | null>;
  impostazioni(chiave: string): Promise<any | null>;
  aggiorna(doc: string, patch: Record<string, unknown>): Promise<void>;
  evento(doc: string, azione: string, dettaglio: Record<string, unknown>, attore?: string): Promise<void>;
  team(authz: string): Promise<boolean>;
  rateOk(chiave: string, max: number, sec: number): Promise<boolean>;
};

// ---------- Stripe: parametri annidati in form-urlencoded ----------
export function formEncode(obj: Record<string, unknown>, prefix = '', out = new URLSearchParams()): URLSearchParams {
  for (const [k, v] of Object.entries(obj)) {
    if (v === undefined || v === null) continue;
    const key = prefix ? `${prefix}[${k}]` : k;
    if (Array.isArray(v)) v.forEach((x, i) => {
      if (x !== null && typeof x === 'object') formEncode(x as Record<string, unknown>, `${key}[${i}]`, out);
      else out.append(`${key}[${i}]`, String(x));
    });
    else if (typeof v === 'object') formEncode(v as Record<string, unknown>, key, out);
    else out.append(key, String(v));
  }
  return out;
}
// versione API fissata: payload stabili; il webhook su Stripe va creato con la stessa versione
export const STRIPE_VERSION = '2026-11-18.endive';
async function stripeApi(key: string, path: string, params?: Record<string, unknown>, method = 'POST', f = fetch, idem = '') {
  const headers: Record<string, string> = { Authorization: 'Bearer ' + key, 'Content-Type': 'application/x-www-form-urlencoded', 'Stripe-Version': STRIPE_VERSION };
  if (idem && method === 'POST') headers['Idempotency-Key'] = idem;
  const r = await f('https://api.stripe.com/v1/' + path, {
    method,
    headers,
    body: params && method !== 'GET' ? formEncode(params).toString() : undefined,
    signal: AbortSignal.timeout(15000),
  });
  const b = await r.json();
  if (!r.ok) throw new Error('Stripe: ' + (b?.error?.message || r.status));
  return b;
}

// ---------- firma dei webhook (schema Stripe: t=…,v1=HMAC-SHA256(secret, t + "." + body)) ----------
async function hmacHex(secret: string, msg: string): Promise<string> {
  const k = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const s = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(msg));
  return [...new Uint8Array(s)].map((b) => b.toString(16).padStart(2, '0')).join('');
}
function uguali(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
export async function verificaFirma(body: string, header: string, secret: string, ora = Date.now(), tolleranza = 300): Promise<boolean> {
  const parti = header.split(',').map((x) => x.trim().split('='));
  const t = parti.find((p) => p[0] === 't')?.[1];
  const v1 = parti.filter((p) => p[0] === 'v1').map((p) => p[1]);
  if (!t || !v1.length) return false;
  if (Math.abs(ora / 1000 - Number(t)) > tolleranza) return false;
  const atteso = await hmacHex(secret, `${t}.${body}`);
  return v1.some((x) => uguali(x, atteso));
}

// ---------- calendario dei canoni ----------
export function aggiungi(unix: number, intervallo: string, n: number): number {
  const d = new Date(unix * 1000);
  if (intervallo === 'year') d.setUTCFullYear(d.getUTCFullYear() + n);
  else d.setUTCMonth(d.getUTCMonth() + n);
  return Math.floor(d.getTime() / 1000);
}

const eur = (c: number) => (Number(c || 0) / 100).toLocaleString('it-IT', { minimumFractionDigits: 2, maximumFractionDigits: 2 }) + ' €';
export function testoCanoni(numero: string, ric: any[], richiesta = false): string {
  const r = ric[0] || {}, n = Math.max(0, Number(r.periodi || 0) - 1), anno = r.intervallo === 'year';
  const can = ric.reduce((a, x) => a + Number(x.importoC || 0), 0);
  return ((richiesta ? `Pagamento previsto dalla richiesta ${numero} di Lotus Pecas Italia, alle condizioni generali di fornitura. Dopo questo primo pagamento, `
    : `Pagamento previsto dal contratto ${numero} firmato con Lotus Pecas Italia. Dopo questo primo pagamento, `) +
    `${n} ${anno ? (n === 1 ? 'canone annuale' : 'canoni annuali') : (n === 1 ? 'canone mensile' : 'canoni mensili')} da ${eur(can)} ` +
    `addebitati in automatico con lo stesso metodo; alla fine del contratto gli addebiti si fermano da soli.`).slice(0, 1200);
}

const dataIt = (iso: string) => { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(iso || '')); return m ? `${m[3]}/${m[2]}/${m[1]}` : ''; };
export function testoRata(numero: string, voce: string, importo: number, richiesta = false): string {
  return ((richiesta ? `Pagamento previsto dalla richiesta ${numero} di Lotus Pecas Italia, alle condizioni generali di fornitura: `
    : `Pagamento previsto dal contratto ${numero} firmato con Lotus Pecas Italia: `) +
    `${voce || 'rata'}, ${eur(importo)}. Nessun addebito automatico: le altre scadenze si pagano dal loro link.`).slice(0, 1200);
}
// stati di una rata in cui il link non si paga più
const QUOTA_CHIUSA = ['pagato', 'in_elaborazione', 'rimborsato', 'contestato', 'annullato'];

export function creaHandler(env: Env, db: Db, f: typeof fetch = fetch) {
  const APP = (env.get('APP_URL') || 'https://lotuspecas-ep.github.io/preventivi-listini/').replace(/\?.*$/, '');
  const KEY = env.get('STRIPE_SECRET_KEY') || '';
  const WHS = env.get('STRIPE_WEBHOOK_SECRET') || '';
  // chiavi standard (sk_) e chiavi private unificate (rk_)
  const TEST = /^(sk|rk)_test_/.test(KEY), LIVE = /^(sk|rk)_live_/.test(KEY);
  const torna = (esito: string, token = '', motivo = '') =>
    redirect(APP + '?pagamento=' + esito + (token ? '&p=' + encodeURIComponent(token) : '') + (motivo ? '&m=' + encodeURIComponent(motivo) : ''));

  // ---- link del cliente: crea (o riusa) la Checkout Session ----
  async function paga(token: string): Promise<Response> {
    if (!/^[0-9a-f]{48}$/.test(token)) return torna('errore', '', 'link');
    if (!KEY) return torna('errore', token, 'config');
    const p = await db.pagamento({ token });
    if (!p) { const q = await db.quota({ token }); return q ? await pagaQuota(q, token) : torna('errore', '', 'link'); }
    // 'annullato': link chiuso perché il pagamento è arrivato fuori da Stripe (v4.11)
    if (['pagato', 'in_elaborazione', 'rimborsato', 'contestato', 'annullato'].includes(p.stato)) return torna('gia', token);
    // v4.19: con rate già pagate o in pagamento con il loro link, il link unico non si paga più
    if ((await db.quote(p.doc_id)).some((q) => ['link_aperto', 'in_elaborazione', 'pagato'].includes(q.stato))) return torna('errore', token, 'rate');
    const imp = (await db.impostazioni('stripe')) || {};
    if (!imp.on) return torna('errore', token, 'modulo');
    const d = await db.documento(p.doc_id);
    // v4.17: la richiesta di pagamento diretta (PG-) si paga appena inviata; l'ordine solo dopo la firma
    const richiesta = d?.tipo === 'pagamento';
    if (!d || (richiesta ? d.status !== 'inviato' : d.status !== 'firmato')) return torna('errore', token, richiesta ? 'richiesta' : 'firma');
    // il metodo non si controlla qui: il pagamento esiste solo se pagamento_prepara l'ha validato
    // (dalla v4.5 anche per documenti firmati con altro metodo: link creato dopo la firma)
    // sessione ancora valida per almeno 10 minuti: si riusa
    if (p.sessione && p.sessione_url && p.stato === 'link_aperto' && new Date(p.sessione_scade).getTime() > Date.now() + 600000) return redirect(p.sessione_url);

    const piano = p.piano || {};
    const ric: any[] = Array.isArray(piano.ricorrenti) ? piano.ricorrenti : [];
    const numero = d.numero || d.payload?.head?.numero || p.doc_id;
    const etichetta = (richiesta ? 'Richiesta di pagamento ' : 'Offerta ') + numero;
    const metodi: string[] = [];
    if (imp.sepa !== false) metodi.push('sepa_debit');
    if (imp.carta !== false && Number(piano.primoC || 0) <= Number(imp.carta_max || 0) * 100) metodi.push('card');
    if (!metodi.length) return torna('errore', token, 'metodi');
    const righe: any[] = [];
    if (Number(piano.unaTantumC) > 0) righe.push({ quantity: 1, price_data: { currency: 'eur', unit_amount: Number(piano.unaTantumC),
      product_data: { name: `${etichetta} · importo una tantum` } } });
    ric.forEach((r) => righe.push({ quantity: 1, price_data: { currency: 'eur', unit_amount: Number(r.importoC),
      recurring: { interval: r.intervallo === 'year' ? 'year' : 'month' },
      product_data: { name: `${String(r.nome || 'Canone').slice(0, 200)} · canone ${r.intervallo === 'year' ? 'annuale' : 'mensile'} (${r.periodi})` } } }));
    if (!righe.length) return torna('errore', token, 'importo');
    const meta = { doc_id: p.doc_id, numero, origine: 'copia-commissioni' };
    const email = String(d.payload?.cli?.email || '').trim();
    const params: Record<string, unknown> = {
      mode: ric.length ? 'subscription' : 'payment',
      line_items: righe,
      allowed_payment_method_types: metodi, // endive: payment_method_types non più accettato
      client_reference_id: p.doc_id,
      metadata: meta,
      locale: 'it',
      success_url: APP + '?pagamento=ok&p=' + token,
      cancel_url: APP + '?pagamento=annullato&p=' + token,
      customer_email: /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) ? email : undefined,
    };
    // solo in modalità test e con impostazione test_clock: cliente legato a un test clock (rinnovi simulati)
    let clock = '';
    if (TEST && imp.test_clock === true) {
      const tc = await stripeApi(KEY, 'test_helpers/test_clocks', { frozen_time: Math.floor(Date.now() / 1000), name: `Offerta ${numero}`.slice(0, 300) }, 'POST', f);
      const cu = await stripeApi(KEY, 'customers', { email: params.customer_email, test_clock: tc.id, metadata: meta }, 'POST', f);
      clock = tc.id; params.customer = cu.id; params.customer_email = undefined;
    }
    const testi: Record<string, unknown> = {};
    if (ric.length) {
      params.subscription_data = { metadata: meta, description: etichetta };
      // il consenso al riutilizzo del metodo lo mostra Stripe; qui il collegamento al contratto firmato (o alla richiesta)
      testi.submit = { message: testoCanoni(numero, ric, richiesta) };
    }
    else { if (!params.customer) params.customer_creation = 'always'; params.payment_intent_data = { metadata: meta, description: etichetta }; }
    // v4.17: senza un contratto firmato, il cliente accetta le condizioni generali nel Checkout
    if (richiesta) {
      params.consent_collection = { terms_of_service: 'required' };
      testi.terms_of_service_acceptance = { message: `Accetto le [condizioni generali di fornitura](${APP}termini.html) di Lotus Pecas Italia per la richiesta ${numero}.` };
    }
    if (Object.keys(testi).length) params.custom_text = testi;
    let s: any;
    try { s = await stripeApi(KEY, 'checkout/sessions', params, 'POST', f, `sess-${token}-${clock}-${Math.floor(Date.now() / 60000)}`); }
    catch (e) {
      const m = String((e as Error).message || e);
      // URL delle condizioni non impostato su Stripe (Impostazioni → Dettagli pubblici): il cliente vede un messaggio chiaro
      if (richiesta && /terms of service|terms_of_service/i.test(m)) {
        await db.evento(p.doc_id, 'pagamento_avviso', { errore: 'Condizioni di vendita non impostate su Stripe (Dettagli pubblici → Termini di servizio): ' + m.slice(0, 300) });
        return torna('errore', token, 'termini');
      }
      throw e;
    }
    if (clock) await db.evento(p.doc_id, 'pagamento_test_clock', { test_clock: clock });
    await db.aggiorna(p.doc_id, { stato: 'link_aperto', sessione: s.id, sessione_url: s.url,
      sessione_scade: new Date((s.expires_at || Math.floor(Date.now() / 1000) + 86400) * 1000).toISOString() });
    await db.evento(p.doc_id, 'pagamento_link_aperto', { sessione: s.id, metodi });
    return redirect(s.url);
  }

  // ---- v4.19: link di una rata ----
  async function pagaQuota(q: any, token: string): Promise<Response> {
    if (QUOTA_CHIUSA.includes(q.stato)) return torna('gia', token);
    const imp = (await db.impostazioni('stripe')) || {};
    if (!imp.on) return torna('errore', token, 'modulo');
    const d = await db.documento(q.doc_id);
    const richiesta = d?.tipo === 'pagamento';
    if (!d || (richiesta ? d.status !== 'inviato' : d.status !== 'firmato')) return torna('errore', token, richiesta ? 'richiesta' : 'firma');
    // il link unico del documento è chiuso dalla patch 3b quando nasce il primo link per rata: se è ancora attivo, ci si ferma
    const x = await db.pagamento({ doc: q.doc_id });
    if (x && x.stato !== 'annullato') return torna('errore', token, 'link');
    // quanto resta della rata: incassi del documento (anche registrati a mano) contro le rate fino a questa
    const gia = await db.incassato(q.doc_id);
    const importo = Math.min(Number(q.importo_c), Number(q.coperto_c) - gia);
    if (importo <= 0) {
      await db.aggiornaQuota(q.doc_id, q.quota, { stato: 'annullato', sessione_url: null, sessione_scade: null });
      return torna('gia', token);
    }
    if (q.sessione && q.sessione_url && q.stato === 'link_aperto' && importo === Number(q.importo_c)
      && new Date(q.sessione_scade).getTime() > Date.now() + 600000) return redirect(q.sessione_url);
    const numero = d.numero || d.payload?.head?.numero || q.doc_id;
    const etichetta = (richiesta ? 'Richiesta di pagamento ' : 'Offerta ') + numero;
    const voce = String(q.voce || ('Rata ' + (Number(q.quota) + 1))).slice(0, 80);
    const metodi: string[] = [];
    if (imp.sepa !== false) metodi.push('sepa_debit');
    if (imp.carta !== false && importo <= Number(imp.carta_max || 0) * 100) metodi.push('card');
    if (!metodi.length) return torna('errore', token, 'metodi');
    const meta = { doc_id: q.doc_id, quota: String(q.quota), numero, origine: 'copia-commissioni' };
    const email = String(d.payload?.cli?.email || '').trim();
    const scad = dataIt(q.scadenza);
    const params: Record<string, unknown> = {
      mode: 'payment',
      line_items: [{ quantity: 1, price_data: { currency: 'eur', unit_amount: importo,
        product_data: { name: `${etichetta} · ${voce}${scad ? ' · scadenza ' + scad : ''}`.slice(0, 250) } } }],
      allowed_payment_method_types: metodi,
      client_reference_id: q.doc_id,
      metadata: meta,
      locale: 'it',
      success_url: APP + '?pagamento=ok&p=' + token,
      cancel_url: APP + '?pagamento=annullato&p=' + token,
      customer_email: /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) ? email : undefined,
      customer_creation: 'always',
      payment_intent_data: { metadata: meta, description: `${etichetta} · ${voce}` },
    };
    const testi: Record<string, unknown> = { submit: { message: testoRata(numero, voce, importo, richiesta) } };
    if (richiesta) {
      params.consent_collection = { terms_of_service: 'required' };
      testi.terms_of_service_acceptance = { message: `Accetto le [condizioni generali di fornitura](${APP}termini.html) di Lotus Pecas Italia per la richiesta ${numero}.` };
    }
    params.custom_text = testi;
    let s: any;
    try { s = await stripeApi(KEY, 'checkout/sessions', params, 'POST', f, `sessq-${token}-${importo}-${Math.floor(Date.now() / 60000)}`); }
    catch (e) {
      const m = String((e as Error).message || e);
      if (richiesta && /terms of service|terms_of_service/i.test(m)) {
        await db.evento(q.doc_id, 'pagamento_avviso', { errore: 'Condizioni di vendita non impostate su Stripe (Dettagli pubblici → Termini di servizio): ' + m.slice(0, 300) });
        return torna('errore', token, 'termini');
      }
      throw e;
    }
    await db.aggiornaQuota(q.doc_id, q.quota, { stato: 'link_aperto', sessione: s.id, sessione_url: s.url,
      sessione_scade: new Date((s.expires_at || Math.floor(Date.now() / 1000) + 86400) * 1000).toISOString() });
    await db.evento(q.doc_id, 'pagamento_link_aperto', { sessione: s.id, metodi, quota: q.quota, voce, importo_c: importo });
    return redirect(s.url);
  }

  // ---- dettaglio per l'app (solo team): letto da Stripe al momento ----
  const quandoIso = (t: unknown) => (t ? new Date(Number(t) * 1000).toISOString() : null);
  function metodoInfo(pm: any, ch?: any) {
    if (!pm || typeof pm !== 'object') return null;
    if (pm.type === 'card') return { tipo: 'card', marca: pm.card?.brand || '', ultime: pm.card?.last4 || '',
      scadenza: pm.card?.exp_month ? String(pm.card.exp_month).padStart(2, '0') + '/' + String(pm.card.exp_year || '').slice(-2) : '',
      paese: pm.card?.country || '', wallet: pm.card?.wallet?.type || '' };
    if (pm.type === 'sepa_debit') return { tipo: 'sepa_debit', banca: pm.sepa_debit?.bank_code || '', paese: pm.sepa_debit?.country || '',
      ultime: pm.sepa_debit?.last4 || '', mandato: ch?.payment_method_details?.sepa_debit?.mandate || '' };
    return { tipo: String(pm.type || '') };
  }
  async function dettaglio(p: any, quote: any[] = []) {
    const out: any = { stato: p.stato, modalita: LIVE ? 'live' : KEY ? 'test' : '', metodo: null, abbonamento: null, pagamenti: [], link: {}, cliente: null,
      rate: quote.map((q) => ({ quota: q.quota, voce: q.voce, scadenza: q.scadenza, importo_c: Number(q.importo_c), stato: q.stato, metodo: q.metodo || null,
        incassato_c: Number(q.incassato_c || 0), incassato_il: q.incassato_il || null, stripe_pi: q.stripe_pi || null })) };
    if (!KEY) return out;
    let conto = '';
    try { const a = await stripeApi(KEY, 'account', undefined, 'GET', f); conto = a?.id || ''; } catch (_) { /* solo per il link alla Dashboard */ }
    const dash = 'https://dashboard.stripe.com/' + (conto ? conto + '/' : '') + (LIVE ? '' : 'test/');
    if (p.stripe_customer) out.link.cliente = dash + 'customers/' + p.stripe_customer;
    if (p.stripe_sub) {
      const sub = await stripeApi(KEY, 'subscriptions/' + p.stripe_sub + '?expand[]=default_payment_method&expand[]=customer', undefined, 'GET', f);
      const it = sub?.items?.data?.[0] || {};
      const fine = Number(sub?.cancel_at || 0), fp = Number(it.current_period_end || 0);
      out.metodo = metodoInfo(sub?.default_payment_method);
      out.cliente = sub?.customer && typeof sub.customer === 'object' ? { email: sub.customer.email || '', nome: sub.customer.name || '' } : null;
      out.abbonamento = { stato: sub?.status || '', inizio: quandoIso(sub?.start_date), fine: quandoIso(fine || null),
        prossimo: sub?.status === 'active' && fp && (!fine || fp < fine) ? quandoIso(fp) : null,
        canone_c: Number(it.price?.unit_amount ?? it.plan?.amount ?? 0), intervallo: it.price?.recurring?.interval || it.plan?.interval || '' };
      const inv = await stripeApi(KEY, 'invoices?subscription=' + encodeURIComponent(p.stripe_sub) + '&limit=50', undefined, 'GET', f);
      out.pagamenti = (inv?.data || []).map((i: any) => ({ id: i.id, numero: i.number || '',
        data: quandoIso(i.status_transitions?.paid_at || i.created), importo_c: Number(i.status === 'paid' ? i.amount_paid : i.amount_due),
        stato: i.status, voce: i.billing_reason === 'subscription_create' ? 'primo' : i.billing_reason === 'subscription_cycle' ? 'canone' : String(i.billing_reason || ''),
        periodo: i.lines?.data?.[0]?.period ? { da: quandoIso(i.lines.data[0].period.start), a: quandoIso(i.lines.data[0].period.end) } : null,
        url: i.hosted_invoice_url || null, pdf: i.invoice_pdf || null }));
      out.link.stripe = dash + 'subscriptions/' + p.stripe_sub;
    } else if (p.stripe_pi) {
      const pi = await stripeApi(KEY, 'payment_intents/' + p.stripe_pi + '?expand[]=payment_method&expand[]=latest_charge&expand[]=customer', undefined, 'GET', f);
      const ch = pi?.latest_charge && typeof pi.latest_charge === 'object' ? pi.latest_charge : null;
      out.metodo = metodoInfo(pi?.payment_method, ch);
      out.cliente = pi?.customer && typeof pi.customer === 'object' ? { email: pi.customer.email || '', nome: pi.customer.name || '' }
        : ch?.billing_details ? { email: ch.billing_details.email || '', nome: ch.billing_details.name || '' } : null;
      out.pagamenti = [{ id: pi?.id, numero: '', data: quandoIso(ch?.created || pi?.created), importo_c: Number(pi?.amount_received || pi?.amount || 0),
        stato: pi?.status || '', voce: 'unico', rimborsato_c: Number(ch?.amount_refunded || 0), url: ch?.receipt_url || null, pdf: null }];
      out.link.stripe = dash + 'payments/' + p.stripe_pi;
    }
    out.rate.forEach((r: any) => { if (r.stripe_pi) r.link = dash + 'payments/' + r.stripe_pi; });
    return out;
  }

  // ---- webhook ----
  async function webhook(req: Request): Promise<Response> {
    const body = await req.text();
    if (!WHS || !(await verificaFirma(body, req.headers.get('stripe-signature') || '', WHS))) return json({ error: 'FIRMA' }, 400);
    const ev = JSON.parse(body);
    const o = ev.data?.object || {};
    const docMeta = o.metadata?.doc_id || o.client_reference_id || '';
    const subId = typeof o.subscription === 'string' ? o.subscription
      : (o.parent?.subscription_details?.subscription || (o.object === 'subscription' ? o.id : ''));
    const piId = typeof o.payment_intent === 'string' ? o.payment_intent : (o.object === 'payment_intent' ? o.id : '');
    // v4.19: eventi di un link per rata (metadati del Checkout e del pagamento, copiati sull'addebito)
    const qMeta = o.metadata?.quota;
    if (docMeta && qMeta !== undefined && qMeta !== null && String(qMeta) !== '') return await webhookQuota(ev, o, docMeta, Number(qMeta), piId);
    if (!docMeta && piId) { const qq = await db.quota({ pi: piId }); if (qq) return await webhookQuota(ev, o, qq.doc_id, Number(qq.quota), piId); }
    const p = docMeta ? await db.pagamento({ doc: docMeta })
      : subId ? await db.pagamento({ sub: subId }) : piId ? await db.pagamento({ pi: piId }) : null;
    if (!p) return json({ ok: true, ignorato: 'nessun pagamento collegato' });
    const visti: any[] = Array.isArray(p.eventi) ? p.eventi : [];
    if (visti.some((e) => e.id === ev.id)) return json({ ok: true, duplicato: true });
    const patch: Record<string, unknown> = {};
    const ab = { ...(p.abbonamento || {}) };
    const quando = new Date((ev.created || Date.now() / 1000) * 1000).toISOString();
    let azione = '';
    switch (ev.type) {
      case 'checkout.session.completed': {
        if (p.stato === 'annullato') await db.evento(p.doc_id, 'pagamento_avviso',
          { errore: 'Pagato su Stripe dopo la registrazione di un pagamento fuori Stripe: verificare ed eventualmente rimborsare.' });
        patch.sessione = o.id; patch.stripe_customer = o.customer || null;
        // v4.17: accettazione delle condizioni nel Checkout (richieste di pagamento dirette)
        if (o.consent?.terms_of_service) await db.evento(p.doc_id, 'condizioni_accettate', { termini: o.consent.terms_of_service, sessione: o.id });
        if (o.subscription) patch.stripe_sub = o.subscription;
        if (o.payment_intent) patch.stripe_pi = o.payment_intent;
        if (o.payment_status === 'paid' || o.payment_status === 'no_payment_required') {
          patch.stato = 'pagato'; patch.incassato_c = Number(p.incassato_c || 0) + Number(o.amount_total || 0); azione = 'pagamento_ricevuto';
          patch.incassato_il = quando;
        } else { patch.stato = 'in_elaborazione'; azione = 'pagamento_in_elaborazione'; }
        const ric: any[] = p.piano?.ricorrenti || [];
        // metodo effettivo scelto dal cliente nel Checkout
        try {
          if (o.subscription) { const sm = await stripeApi(KEY, 'subscriptions/' + o.subscription + '?expand[]=default_payment_method', undefined, 'GET', f); if (sm?.default_payment_method?.type) patch.metodo = sm.default_payment_method.type; }
          else if (o.payment_intent) { const pm = await stripeApi(KEY, 'payment_intents/' + o.payment_intent + '?expand[]=payment_method', undefined, 'GET', f); if (pm?.payment_method?.type) patch.metodo = pm.payment_method.type; }
        } catch (_) { /* il metodo è informativo: non blocca il webhook */ }
        if (o.subscription && ric.length) {
          // fine dei canoni: N periodi esatti dall'ancora dell'abbonamento (non dall'ora dell'evento:
          // qualche secondo dopo la fine del periodo N aprirebbe un periodo N+1), senza conguagli
          let ancora = Math.floor(ev.created || Date.now() / 1000);
          try { const sub = await stripeApi(KEY, 'subscriptions/' + o.subscription, undefined, 'GET', f); ancora = Number(sub.billing_cycle_anchor || sub.start_date || ancora); }
          catch (e) { await db.evento(p.doc_id, 'pagamento_avviso', { errore: 'ancora: ' + String((e as Error).message || e) }); }
          const fine = aggiungi(ancora, ric[0].intervallo, Number(ric[0].periodi));
          try { await stripeApi(KEY, 'subscriptions/' + o.subscription, { cancel_at: fine, proration_behavior: 'none' }, 'POST', f); }
          catch (e) { await db.evento(p.doc_id, 'pagamento_avviso', { errore: String((e as Error).message || e) }); }
          Object.assign(ab, { stato: 'attivo', periodi: Number(ric[0].periodi), pagati: 0, fine: new Date(fine * 1000).toISOString() });
          if (patch.stato === 'pagato') ab.pagati = 1;
        }
        break;
      }
      case 'checkout.session.async_payment_succeeded':
        patch.stato = 'pagato'; patch.incassato_c = Number(p.incassato_c || 0) + Number(o.amount_total || 0); azione = 'pagamento_ricevuto';
        patch.incassato_il = quando;
        if (ab.periodi) ab.pagati = Math.max(1, Number(ab.pagati || 0));
        break;
      case 'checkout.session.async_payment_failed':
        patch.stato = 'fallito'; azione = 'pagamento_fallito'; break;
      case 'checkout.session.expired':
        if (p.stato === 'link_aperto' && p.sessione === o.id) { patch.stato = 'da_pagare'; patch.sessione = null; patch.sessione_url = null; patch.sessione_scade = null; }
        azione = 'pagamento_link_scaduto'; break;
      case 'invoice.paid':
        if (o.billing_reason === 'subscription_cycle') {
          ab.pagati = Number(ab.pagati || 0) + 1; ab.stato = 'attivo';
          // pagata fuori Stripe (v4.11): amount_paid può essere 0, conta l'importo della fattura
          const importo = o.paid_out_of_band ? Number(o.amount_due || o.total || 0) : Number(o.amount_paid || 0);
          patch.incassato_c = Number(p.incassato_c || 0) + importo; azione = o.paid_out_of_band ? 'canone_pagato_fuori_stripe' : 'canone_pagato';
          patch.incassato_il = o.status_transitions?.paid_at ? new Date(Number(o.status_transitions.paid_at) * 1000).toISOString() : quando;
        } else return json({ ok: true, ignorato: o.billing_reason });
        break;
      case 'invoice.payment_failed':
        ab.stato = 'insoluto'; azione = 'canone_non_pagato'; break;
      case 'customer.subscription.deleted':
        ab.stato = Number(ab.pagati || 0) >= Number(ab.periodi || 0) ? 'concluso' : 'interrotto'; azione = 'abbonamento_chiuso'; break;
      case 'charge.refunded':
        if (o.refunded) patch.stato = 'rimborsato';
        patch.incassato_c = Math.max(0, Number(p.incassato_c || 0) - Number(o.amount_refunded || 0)); azione = 'pagamento_rimborsato'; break;
      case 'charge.dispute.created':
        patch.stato = 'contestato'; azione = 'pagamento_contestato'; break;
      default:
        return json({ ok: true, ignorato: ev.type });
    }
    if (Object.keys(ab).length) patch.abbonamento = ab;
    patch.eventi = [{ id: ev.id, tipo: ev.type, at: new Date((ev.created || Date.now() / 1000) * 1000).toISOString() }, ...visti].slice(0, 100);
    await db.aggiorna(p.doc_id, patch);
    if (azione) await db.evento(p.doc_id, azione, { evento: ev.type, stato: patch.stato || p.stato, importo_c: o.amount_total ?? o.amount_paid ?? null });
    return json({ ok: true });
  }

  // ---- v4.19: webhook di una rata ----
  async function webhookQuota(ev: any, o: any, doc: string, quota: number, piId: string): Promise<Response> {
    const q = await db.quota({ doc, quota });
    if (!q) return json({ ok: true, ignorato: 'rata senza link' });
    const visti: any[] = Array.isArray(q.eventi) ? q.eventi : [];
    if (visti.some((e) => e.id === ev.id)) return json({ ok: true, duplicato: true });
    const patch: Record<string, unknown> = {};
    const quando = new Date((ev.created || Date.now() / 1000) * 1000).toISOString();
    let azione = '', incassa = 0, metodo = String(q.metodo || '');
    switch (ev.type) {
      case 'checkout.session.completed':
        if (q.stato === 'annullato') await db.evento(doc, 'pagamento_avviso',
          { quota, errore: 'Rata pagata su Stripe dopo la chiusura del suo link: verificare ed eventualmente rimborsare.' });
        patch.sessione = o.id; patch.stripe_customer = o.customer || null;
        if (o.consent?.terms_of_service) await db.evento(doc, 'condizioni_accettate', { termini: o.consent.terms_of_service, sessione: o.id, quota });
        if (o.payment_intent) patch.stripe_pi = o.payment_intent;
        try { if (o.payment_intent) { const pm = await stripeApi(KEY, 'payment_intents/' + o.payment_intent + '?expand[]=payment_method', undefined, 'GET', f); if (pm?.payment_method?.type) metodo = patch.metodo = pm.payment_method.type; } }
        catch (_) { /* informativo */ }
        if (o.payment_status === 'paid' || o.payment_status === 'no_payment_required') {
          if (q.stato !== 'pagato') { patch.stato = 'pagato'; incassa = Number(o.amount_total || 0); azione = 'pagamento_ricevuto'; }
        } else { patch.stato = 'in_elaborazione'; azione = 'pagamento_in_elaborazione'; }
        break;
      case 'checkout.session.async_payment_succeeded':
        if (q.stato !== 'pagato') { patch.stato = 'pagato'; incassa = Number(o.amount_total || 0); azione = 'pagamento_ricevuto'; }
        break;
      case 'checkout.session.async_payment_failed':
        patch.stato = 'fallito'; azione = 'pagamento_fallito'; break;
      case 'checkout.session.expired':
        if (q.stato === 'link_aperto' && q.sessione === o.id) { patch.stato = 'da_pagare'; patch.sessione = null; patch.sessione_url = null; patch.sessione_scade = null; }
        azione = 'pagamento_link_scaduto'; break;
      case 'charge.refunded': {
        // importo ancora incassato della rata = addebito - rimborsato (cumulativo su Stripe)
        const resta = Math.max(0, Number(o.amount || 0) - Number(o.amount_refunded || 0));
        const delta = Number(q.incassato_c || 0) - resta;
        if (o.refunded) patch.stato = 'rimborsato';
        if (delta > 0) { patch.incassato_c = resta; incassa = -delta; }
        azione = 'pagamento_rimborsato'; break;
      }
      case 'charge.dispute.created':
        patch.stato = 'contestato'; azione = 'pagamento_contestato'; break;
      default:
        return json({ ok: true, ignorato: ev.type });
    }
    if (incassa > 0) { patch.incassato_c = Number(q.incassato_c || 0) + incassa; patch.incassato_il = quando; }
    patch.eventi = [{ id: ev.id, tipo: ev.type, at: quando }, ...visti].slice(0, 50);
    await db.aggiornaQuota(doc, quota, patch);
    if (incassa) await db.quotaIncassa(doc, quota, incassa, quando.slice(0, 10), String(patch.stripe_pi || q.stripe_pi || piId || o.id || ''), metodo);
    if (azione) await db.evento(doc, azione, { evento: ev.type, quota, voce: q.voce, stato: patch.stato || q.stato, importo_c: o.amount_total ?? o.amount_refunded ?? null });
    return json({ ok: true, quota });
  }
  // ---- v4.19: rate coperte da pagamenti registrati a mano: le sessioni aperte scadono ----
  async function chiudiQuote(doc: string): Promise<Response> {
    const gia = await db.incassato(doc);
    let chiuse = 0;
    for (const q of await db.quote(doc)) {
      if (!['da_pagare', 'link_aperto', 'fallito'].includes(q.stato) || gia < Number(q.coperto_c)) continue;
      if (q.sessione && KEY) {
        try { await stripeApi(KEY, 'checkout/sessions/' + encodeURIComponent(q.sessione) + '/expire', {}, 'POST', f); }
        catch (e) { const m = String((e as Error).message || e); if (!/expire|status|complete/i.test(m)) throw e; }
      }
      await db.aggiornaQuota(doc, Number(q.quota), { stato: 'annullato', sessione_url: null, sessione_scade: null });
      await db.evento(doc, 'pagamento_link_chiuso', { quota: q.quota, voce: q.voce, motivo: 'rata pagata fuori da Stripe' });
      chiuse++;
    }
    return json({ ok: true, chiuse });
  }
  // ---- v4.19: una sessione Checkout del documento da far scadere (link sostituito) ----
  async function chiudiSessione(doc: string, sessione: string): Promise<Response> {
    if (!/^cs_[A-Za-z0-9_]+$/.test(sessione)) return json({ error: 'SESSIONE' }, 400);
    if (!KEY) return json({ ok: true, chiusa: false });
    const s = await stripeApi(KEY, 'checkout/sessions/' + encodeURIComponent(sessione), undefined, 'GET', f);
    if ((s?.metadata?.doc_id || s?.client_reference_id) !== doc) return json({ error: 'DOCUMENTO' }, 403);
    if (s.status !== 'open') return json({ ok: true, chiusa: false, stato: s.status });
    const r = await stripeApi(KEY, 'checkout/sessions/' + encodeURIComponent(sessione) + '/expire', {}, 'POST', f);
    await db.evento(doc, 'pagamento_link_chiuso', { sessione, motivo: 'link sostituito' });
    return json({ ok: true, chiusa: r?.status === 'expired' });
  }

  // ---- v4.11: link chiuso dopo un pagamento registrato fuori da Stripe ----
  async function chiudi(p: any): Promise<Response> {
    if (p.stato !== 'annullato') return json({ error: 'STATO', stato: p.stato }, 409);
    if (!p.sessione || !KEY) return json({ ok: true, chiusa: false });
    let chiusa = false;
    try { const s = await stripeApi(KEY, 'checkout/sessions/' + encodeURIComponent(p.sessione) + '/expire', {}, 'POST', f); chiusa = s?.status === 'expired'; }
    catch (e) { const m = String((e as Error).message || e); if (!/expire|status|complete/i.test(m)) throw e; }
    await db.evento(p.doc_id, 'pagamento_link_chiuso', { sessione: p.sessione, chiusa });
    return json({ ok: true, chiusa });
  }
  // ---- v4.11: canone non riuscito pagato in altro modo ----
  const METODI = ['bonifico', 'riba', 'sdd', 'assegno', 'contanti', 'escrow', 'pos', 'altro'];
  async function canoneFuoriStripe(p: any, b: any, chi: string): Promise<Response> {
    if (!KEY) return json({ error: 'CONFIG' }, 400);
    if (!p.stripe_sub) return json({ error: 'NESSUN_ABBONAMENTO' }, 409);
    const metodo = String(b.metodo || ''), rif = String(b.riferimento || '').trim().slice(0, 80), data = String(b.data || '').slice(0, 10);
    if (!METODI.includes(metodo)) return json({ error: 'METODO_NON_VALIDO' }, 400);
    const inv = await stripeApi(KEY, 'invoices?subscription=' + encodeURIComponent(p.stripe_sub) + '&status=open&limit=10', undefined, 'GET', f);
    const aperte: any[] = (inv?.data || []).sort((a: any, z: any) => Number(z.created || 0) - Number(a.created || 0));
    if (!aperte.length) return json({ error: 'NESSUNA_FATTURA_APERTA' }, 409);
    const fa = aperte[0];
    await stripeApi(KEY, 'invoices/' + fa.id, { metadata: { pagato_fuori_stripe: metodo, riferimento: rif, data, registrato_da: chi } }, 'POST', f);
    await stripeApi(KEY, 'invoices/' + fa.id + '/pay', { paid_out_of_band: true }, 'POST', f, `oob-${fa.id}`);
    await db.evento(p.doc_id, 'canone_registrato_fuori_stripe', { fattura: fa.id, importo_c: Number(fa.amount_due || 0), metodo, riferimento: rif, data }, chi);
    return json({ ok: true, fattura: fa.id, importo_c: Number(fa.amount_due || 0) });
  }

  const AMMESSE = origini(env);
  async function gestisci(req: Request): Promise<Response> {
    if (req.method === 'OPTIONS') return new Response('ok');
    try {
      if (req.method === 'GET') {
        if (!(await db.rateOk('pay:' + ipDi(req), 30, 60))) return torna('errore', '', 'servizio');
        return await paga(new URL(req.url).searchParams.get('p') || '');
      }
      if (req.method !== 'POST') return json({ error: 'METODO' }, 405);
      if (req.headers.get('stripe-signature')) return await webhook(req);
      if (!(await db.rateOk('app:' + ipDi(req), 60, 60))) return json({ error: 'TROPPE_RICHIESTE' }, 429);
      const b = await req.json().catch(() => ({}));
      if (b?.azione === 'chiudi_quote' || b?.azione === 'chiudi_sessione') {
        if (!(await db.team(req.headers.get('Authorization') || ''))) return json({ error: 'NON_AUTORIZZATO' }, 403);
        const doc = String(b.doc || '');
        if (!doc) return json({ error: 'DOCUMENTO' }, 400);
        return b.azione === 'chiudi_quote' ? await chiudiQuote(doc) : await chiudiSessione(doc, String(b.sessione || ''));
      }
      if (b?.azione === 'chiudi' || b?.azione === 'canone_fuori_stripe') {
        const authz = req.headers.get('Authorization') || '';
        if (!(await db.team(authz))) return json({ error: 'NON_AUTORIZZATO' }, 403);
        const p = await db.pagamento({ doc: String(b.doc || '') });
        if (!p) return json({ error: 'NESSUN_PAGAMENTO' }, 404);
        if (b.azione === 'chiudi') return await chiudi(p);
        return await canoneFuoriStripe(p, b, emailDi(authz));
      }
      if (b?.azione === 'stato') {
        if (!(await db.team(req.headers.get('Authorization') || ''))) return json({ error: 'NON_AUTORIZZATO' }, 403);
        return json({ configurata: !!KEY, modalita: LIVE ? 'live' : KEY ? 'test' : '', webhook: !!WHS,
          endpoint: (env.get('SUPABASE_URL') || '') + '/functions/v1/lp-pagamenti' });
      }
      if (b?.azione === 'dettaglio') {
        if (!(await db.team(req.headers.get('Authorization') || ''))) return json({ error: 'NON_AUTORIZZATO' }, 403);
        const doc = String(b.doc || '');
        const quote = await db.quote(doc);
        const p = await db.pagamento({ doc });
        if (!p && !quote.length) return json({ error: 'NESSUN_PAGAMENTO' }, 404);
        return json(await dettaglio(p || { stato: 'rate', doc_id: doc }, quote));
      }
      return json({ error: 'AZIONE' }, 400);
    } catch (e) {
      console.error(e);
      if (req.method === 'GET') return torna('errore', new URL(req.url).searchParams.get('p') || '', 'servizio');
      return json({ error: 'ERRORE', dettaglio: String((e as Error).message || e) }, 500);
    }
  }
  return async function handler(req: Request): Promise<Response> {
    return conCors(await gestisci(req), req.headers.get('Origin'), AMMESSE);
  };
}
// email di chi chiama, dal JWT (solo per le note: l'autorizzazione la decide db.team)
function emailDi(authz: string): string {
  try { const t = authz.replace(/^Bearer\s+/i, '').split('.')[1]; return String(JSON.parse(atob(t.replace(/-/g, '+').replace(/_/g, '/'))).email || ''); }
  catch (_) { return ''; }
}

// ---------- collegamento al database (service role) ----------
function dbSupabase(env: Env): Db {
  const url = env.get('SUPABASE_URL')!;
  const sb = createClient(url, chiave(env, 'SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });
  return {
    async pagamento(by) {
      let q = sb.from('pagamenti').select('*');
      if (by.token) q = q.eq('token', by.token); else if (by.doc) q = q.eq('doc_id', by.doc);
      else if (by.sub) q = q.eq('stripe_sub', by.sub); else if (by.pi) q = q.eq('stripe_pi', by.pi); else return null;
      const r = await q.maybeSingle(); if (r.error) throw r.error; return r.data;
    },
    async quota(by) {
      let q = sb.from('pagamenti_quote').select('*');
      if (by.token) q = q.eq('token', by.token);
      else if (by.doc && by.quota !== undefined) q = q.eq('doc_id', by.doc).eq('quota', by.quota);
      else if (by.pi) q = q.eq('stripe_pi', by.pi); else return null;
      const r = await q.maybeSingle();
      if (r.error) { if (/pagamenti_quote/.test(r.error.message || '')) return null; throw r.error; }   // senza patch 3b
      return r.data;
    },
    async quote(doc) {
      const r = await sb.from('pagamenti_quote').select('*').eq('doc_id', doc).order('quota');
      if (r.error) { if (/pagamenti_quote/.test(r.error.message || '')) return []; throw r.error; }
      return r.data || [];
    },
    async aggiornaQuota(doc, quota, patch) {
      const r = await sb.from('pagamenti_quote').update({ ...patch, updated_at: new Date().toISOString() }).eq('doc_id', doc).eq('quota', quota);
      if (r.error) throw r.error;
    },
    async incassato(doc) { const r = await sb.from('incassi').select('incassato_c').eq('doc_id', doc).maybeSingle(); if (r.error) throw r.error; return Number(r.data?.incassato_c || 0); },
    async quotaIncassa(doc, quota, importo, data, riferimento, metodo) {
      const r = await sb.rpc('pagamento_quota_incassa', { p_doc: doc, p_quota: quota, p_importo_c: importo, p_data: data, p_riferimento: riferimento, p_metodo: metodo });
      if (r.error) throw r.error;
    },
    async documento(id) { const r = await sb.from('documenti').select('id,status,tipo,numero,payload').eq('id', id).maybeSingle(); if (r.error) throw r.error; return r.data; },
    async impostazioni(chiave) { const r = await sb.from('impostazioni').select('valore').eq('chiave', chiave).maybeSingle(); return r.data?.valore || null; },
    async aggiorna(doc, patch) { const r = await sb.from('pagamenti').update({ ...patch, updated_at: new Date().toISOString() }).eq('doc_id', doc); if (r.error) throw r.error; },
    async evento(doc, azione, dettaglio, attore) {
      await sb.from('doc_events').insert({ doc_id: doc, action: azione, channel: 'stripe', recipient: '', actor: attore || 'Stripe', detail: dettaglio });
    },
    async team(authz) {
      if (!authz) return false;
      const u = createClient(url, chiave(env, 'SUPABASE_PUBLISHABLE_KEYS', 'SUPABASE_ANON_KEY'), { global: { headers: { Authorization: authz } }, auth: { persistSession: false } });
      const r = await u.rpc('mio_profilo');
      return !r.error && !!r.data?.team;
    },
    async rateOk(k, max, sec) {
      const r = await sb.rpc('rate_ok', { p_chiave: k, p_max: max, p_sec: sec });
      if (r.error) { console.error('rate_ok', r.error.message); return true; }   // senza patch 2s non blocca
      return r.data !== false;
    },
  };
}

// @ts-ignore: Deno solo nel runtime Supabase
// LP_TEST: le prove locali importano il modulo senza avviare il server
if (typeof Deno !== 'undefined' && !Deno.env.get('LP_TEST')) { const env = Deno.env; Deno.serve(creaHandler(env, dbSupabase(env))); }
