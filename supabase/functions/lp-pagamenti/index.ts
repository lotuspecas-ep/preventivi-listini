// Supabase Edge Function "lp-pagamenti" · Copia Commissioni v4.11 · v4.17 richieste di pagamento dirette · v4.19 link per rata · v4.25 email e testi del Checkout · v4.36 abbonamento senza scadenza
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
// v4.25 (email e testi del Checkout):
// - email del Checkout: email del cliente → email scritta nel campo contatti → PEC. Mai un indirizzo del team
//   (@lotuspecas.com / @lotuspecas.it). Se manca tutto resta vuota e la scrive il cliente.
// - testi con le parole del documento: "Ordine N del data" / "Richiesta di pagamento N del data", cliente con
//   P.IVA (C.F. per i privati), cosa si paga oggi e dopo, "IVA inclusa"; dati di Lotus Pecas sotto il pulsante.
// - Link nascosto (wallet_options.link.display=never): mostrava solo la carta salvata e nascondeva il SEPA.
//   Si riattiva con l'impostazione stripe.link = true.
// - una sessione aperta si riusa solo se è stata creata con gli stessi dati (metadata.firma); altrimenti scade
//   e se ne crea una nuova (es. email del cliente corretta, testi nuovi).
//
// v4.26 (patch 3e): rate con addebito automatico. Pagamento digitale + Piano Rateale non modificato a mano, solo
// documenti nuovi: piano.modello = 'abbonamento'. L'acconto (se c'è) è il link della rata 0 (pagamenti_quote, pagaQuota),
// con i centesimi di arrotondamento; le rate sono un abbonamento (questo link, paga) con interval_count 1/2/3.
// - Prima rata entro 25 ore (o passata): si addebita oggi e l'abbonamento parte da oggi (decisione del piano v4.26).
// - Prima rata entro un periodo da oggi: billing_cycle_anchor = data della prima rata, proration none (Checkout:
//   "0,00 € oggi, poi … a partire dal …"; con trial_end Stripe scriverebbe "giorni gratis").
// - Prima rata più lontana di un periodo (Stripe non accetta l'ancora): trial_end = data della prima rata.
// - cancel_at = ancora + N periodi (mesi di calendario, ultimo giorno del mese se manca).
// - Senza acconto i centesimi vanno sulla prima rata: oggi con la rata, oppure voce sulla prima fattura (invoiceitems).
// - Pagato l'acconto, la pagina di ritorno apre il link delle rate (&poi=token). Fatture delle rate in abbonamento.fatture.
// - Rimborso di una rata: si scala solo quella (per addebito), lo stato del link non diventa 'rimborsato'.
// - Azione 'chiudi_abbonamento' (team): recesso, l'abbonamento si chiude subito su Stripe.
// Nota: aggiungi() ora resta nel mese (31/01 + 1 mese = 28/02): prima andava al 03/03 e apriva un periodo in più.
//
// v4.36 (patch 3n): abbonamento senza scadenza (piano.modello = 'continuo'). Righe del documento con rinnovo tacito,
// vincolo minimo e cadenza in payload.abb (il piano deve coincidere con il documento firmato: continuoDi).
// - Il link è un abbonamento SENZA cancel_at: prezzo ogni 1, 2 o 3 mesi (interval_count); prima fattura = canone 1 +
//   voci una tantum. Dopo il vincolo continua alla stessa cadenza fino alla disdetta.
// - Cadenza annuale: nel vincolo si paga a mesi; alla fine del vincolo una subscription schedule passa al prezzo annuale
//   (stesso prodotto, una fase di un anno, poi 'release': l'abbonamento resta annuale).
// - Azione 'disdetta' (team): legge la disdetta registrata in public.rinnovi (rinnovo_disdetta, patch 3n: amministratori o
//   autore), calcola la fine dall'ancora dell'abbonamento (prima scadenza del vincolo o di un rinnovo almeno «preavviso»
//   giorni dopo la data della disdetta, mai prima della fine del vincolo) e la imposta su Stripe (cancel_at, oppure fasi
//   della schedule se il passaggio all'annuale non è ancora avvenuto). Disdetta annullata: si toglie la chiusura.
// - Chiusura: 'concluso' se c'era una disdetta, altrimenti 'interrotto' (es. recesso o insoluto).
// v4.36.1 (prova in sandbox con test clock): il primo canone annuale, emesso dalla schedule al cambio di fase, ha
//   billing_reason 'subscription_update' (non 'subscription_cycle'): per gli abbonamenti senza scadenza conta come canone.
//
// v4.42 (patch 3p): adeguamento ISTAT del canone, registrato a mano nel database (rinnovo_istat: rinnovi.canoni, decorrenza
// all'inizio di un periodo di rinnovo, almeno 60 giorni dopo l'avviso al cliente).
// - Azione 'istat' (team): porta su Stripe i canoni adeguati. Il prezzo cambia dal periodo della decorrenza, senza conguagli:
//   fasi della subscription schedule (una per ogni prezzo futuro, price_data sullo stesso prodotto). Senza cambi futuri la
//   schedule si rilascia e l'abbonamento tiene l'ultimo prezzo.
// - Un solo calcolo (programma) per passaggio all'annuale, adeguamenti e disdetta: la disdetta non cancella più un cambio di
//   prezzo già programmato. Disdetta arrivata fra l'avviso ISTAT e la decorrenza: fine alla decorrenza (art. 4, come l'app).
// - 'stato' risponde istat: true.
//
// v4.42 (patch 3w): link Stripe delle scadenze dei servizi pagati a parte (pagamenti_quote con quota 900–999): Checkout
//   una tantum, incassi nei servizi (pagamento_quota_incassa della 3w), mai nel link dell'ordine. Anticipo a rate con le rate
//   automatiche: piano.antN quote dell'anticipo, ognuna con il suo link; dopo la prima si apre il link delle rate.
//   'stato' risponde anche servizi: true e antRate: true.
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
  incassatoSpa(doc: string): Promise<number>;   // v4.42: incassi dei servizi pagati a parte (incassi.spa)
  quotaIncassa(doc: string, quota: number, importo: number, data: string, riferimento: string, metodo: string): Promise<void>;
  documento(id: string): Promise<any | null>;
  impostazioni(chiave: string): Promise<any | null>;
  aggiorna(doc: string, patch: Record<string, unknown>): Promise<void>;
  evento(doc: string, azione: string, dettaglio: Record<string, unknown>, attore?: string): Promise<void>;
  team(authz: string): Promise<boolean>;
  rateOk(chiave: string, max: number, sec: number): Promise<boolean>;
  rinnovo(doc: string): Promise<any | null>;
  aggiornaRinnovo(doc: string, patch: Record<string, unknown>): Promise<void>;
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
// mesi di calendario: stesso giorno, ultimo giorno del mese se manca (come Stripe e come isoAddMonths dell'app)
export function aggiungi(unix: number, intervallo: string, n: number): number {
  const d = new Date(unix * 1000), mesi = intervallo === 'year' ? 12 * n : n;
  const m = d.getUTCMonth() + mesi, Y = d.getUTCFullYear() + Math.floor(m / 12), M = ((m % 12) + 12) % 12;
  const ultimo = new Date(Date.UTC(Y, M + 1, 0)).getUTCDate();
  return Math.floor(Date.UTC(Y, M, Math.min(d.getUTCDate(), ultimo), d.getUTCHours(), d.getUTCMinutes(), d.getUTCSeconds()) / 1000);
}
// v4.26: data ISO (aaaa-mm-gg) → 00:00 UTC; date di calendario come l'app
export function unixGiorno(iso: string): number {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(iso || ''));
  return m ? Math.floor(Date.UTC(+m[1], +m[2] - 1, +m[3]) / 1000) : NaN;
}
export const isoDi = (unix: number) => new Date(unix * 1000).toISOString().slice(0, 10);
// come parte l'abbonamento delle rate rispetto a ora:
//   'subito' = la prima rata scade entro 25 ore o è passata: si addebita oggi (l'abbonamento parte da oggi)
//   'ancora' = billing_cycle_anchor alla data della prima rata (Stripe la accetta fino a un periodo da oggi)
//   'prova'  = prima rata oltre un periodo: trial_end alla sua data (almeno 48 h: è oltre un mese)
// 25 ore: la sessione Checkout dura 24 ore e l'ancora deve essere ancora futura quando il cliente conferma.
export function avvioRate(prima: string, ogni: number, ora = Date.now() / 1000): { modo: 'subito' | 'ancora' | 'prova'; t: number } {
  const t = unixGiorno(prima);
  if (!isFinite(t) || t < ora + 25 * 3600) return { modo: 'subito', t: Math.floor(ora) };
  if (t <= aggiungi(Math.floor(ora), 'month', ogni) - 300) return { modo: 'ancora', t };
  return { modo: 'prova', t };
}

// numeri come nell'app: punto per le migliaia, virgola per i decimali (1.234,56 €)
export const eur = (c: number) => {
  const v = Math.round(Number(c || 0)), s = v < 0 ? '-' : '', a = Math.abs(v);
  return s + String(Math.floor(a / 100)).replace(/\B(?=(\d{3})+(?!\d))/g, '.') + ',' + String(a % 100).padStart(2, '0') + ' €';
};
export const dataIt = (iso: string) => { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(iso || '')); return m ? `${m[3]}/${m[2]}/${m[1]}` : ''; };

// ---------- v4.25: email e testi del Checkout, con le parole del documento ----------
export const LP_DATI = 'Lotus Pecas Italia S.r.l. · P.IVA e C.F. IT14273320961 · sede legale Viale Sabotino 19/2, 20135 Milano (MI) · info@lotuspecas.it';
const EMAIL_OK = /^[^\s@,;]+@[^\s@,;]+\.[^\s@,;]{2,}$/;
const EMAIL_IN = /[^\s@,;:<>()"']+@[^\s@,;:<>()"']+\.[^\s@,;:<>()"']{2,}/;
const EMAIL_TEAM = /@lotuspecas\.(com|it)$/i;
// email del cliente, poi un'email scritta nel campo contatti (vecchi documenti), poi la PEC; mai un indirizzo del team
export function emailCliente(cli: any): { email: string; fonte: string } {
  const prove: [string, unknown][] = [['email', cli?.email], ['contatti', (EMAIL_IN.exec(String(cli?.contatti || '')) || [''])[0]], ['pec', cli?.pec]];
  for (const [fonte, v] of prove) {
    const e = String(v || '').trim();
    if (EMAIL_OK.test(e) && !EMAIL_TEAM.test(e)) return { email: e, fonte };
  }
  return { email: '', fonte: 'cliente' };   // la scrive il cliente nel Checkout
}

export type Ctx = { rif: string; intro: string; cliente: string };
// "Ordine LP-2026-0013 del 04/11/2026" come nell'app (Incassi → Rate); cliente con P.IVA, C.F. per i privati
export function contesto(d: any, numero: string, richiesta: boolean): Ctx {
  const cli = d?.payload?.cli || {};
  const nome = String(cli.ragione || [cli.nome, cli.cognome].filter(Boolean).join(' ')).replace(/\s+/g, ' ').trim();
  const id = String(cli.piva || '').trim();
  const cliente = nome ? nome + (id ? ` (${cli.soggetto === 'privato' ? 'C.F.' : 'P.IVA'} ${id})` : '') : '';
  const data = dataIt(d?.payload?.head?.data);
  const rif = `${richiesta ? 'Richiesta di pagamento' : 'Ordine'} ${numero}${data ? ' del ' + data : ''}`;
  const intro = richiesta
    ? `${rif} di Lotus Pecas Italia S.r.l.${cliente ? ' a ' + cliente : ''}, alle condizioni generali di fornitura.`
    : `${rif} tra Lotus Pecas Italia S.r.l.${cliente ? ' e ' + cliente : ''}, firmato dal cliente.`;
  return { rif, intro, cliente };
}
const periodi = (anno: boolean, n: number) => anno ? (n === 1 ? 'canone annuale' : 'canoni annuali') : (n === 1 ? 'canone mensile' : 'canoni mensili');
const conCliente = (t: string, c: Ctx) => t + (c.cliente ? ' · ' + c.cliente : '');

// link con canoni automatici: cosa si paga oggi e cosa viene addebitato dopo
export function testoCanoni(c: Ctx, ric: any[], unaC = 0): string {
  const r = ric[0] || {}, n = Math.max(1, Number(r.periodi || 0)), anno = r.intervallo === 'year';
  const can = ric.reduce((a, x) => a + Number(x.importoC || 0), 0), tipo = anno ? 'canone annuale' : 'canone';
  const oggi = unaC > 0 ? `importo una tantum ${eur(unaC)} + ${tipo} 1 di ${n} ${eur(can)}, totale ${eur(unaC + can)}` : `${tipo} 1 di ${n}, ${eur(can)}`;
  const giro = anno ? 'un anno' : 'un mese';
  const poi = n <= 1 ? ''
    : n === 2 ? ` Poi: ${tipo} 2 di 2, ${eur(can)}, addebitato in automatico con lo stesso metodo ${giro} dopo questo pagamento; dopo gli addebiti si fermano da soli.`
    : ` Poi: ${anno ? 'canoni annuali' : 'canoni'} dal 2 al ${n}, ${eur(can)} ciascuno, addebitati in automatico con lo stesso metodo ogni ${anno ? 'anno' : 'mese'} a partire da ${giro} dopo questo pagamento; dopo il ${n}° gli addebiti si fermano da soli.`;
  return `${c.intro} Oggi: ${oggi}.${poi} Importi IVA inclusa.`.slice(0, 1200);
}
// link unico senza canoni
export function testoUnico(c: Ctx, importoC: number): string {
  return `${c.intro} Questo pagamento: importo una tantum, ${eur(importoC)} IVA inclusa. Pagamento unico: nessun addebito automatico.`.slice(0, 1200);
}
// link di una rata (importoC può essere il resto di una rata già pagata in parte)
export function testoRata(c: Ctx, voce: string, scad: string, importoC: number, rataC = importoC): string {
  const resto = rataC > importoC ? ` (resto della rata da ${eur(rataC)}, già pagata in parte)` : '';
  return `${c.intro} Questo pagamento: ${voce || 'rata'}${scad ? ', scadenza ' + scad : ''}, ${eur(importoC)} IVA inclusa${resto}. Nessun addebito automatico: ogni altra scadenza si paga dal suo link.`.slice(0, 1200);
}
// v4.26: piano delle rate con addebito automatico (piano.modello = 'abbonamento')
export type Rate = { n: number; ogni: number; rataC: number; centC: number; accontoC: number; prima: string; quota: number; canoni: boolean; antN: number };
export function rateDi(piano: any): Rate | null {
  if (piano?.modello !== 'abbonamento') return null;
  const r = (Array.isArray(piano.ricorrenti) ? piano.ricorrenti : [])[0] || {};
  const n = Number(r.periodi || 0), ogni = Number(r.ogni || 1), rataC = Number(r.importoC || 0);
  if (!(n >= 2) || ![1, 2, 3].includes(ogni) || !(rataC > 0) || !isFinite(unixGiorno(piano.prima))) return null;
  return { n, ogni, rataC, centC: Math.max(0, Number(piano.unaTantumC || 0)), accontoC: Math.max(0, Number(piano.accontoC || 0)),
    prima: String(piano.prima), quota: Number(piano.quota ?? 0), canoni: piano.parola === 'canoni',
    antN: Math.max(1, Math.min(6, Math.floor(Number(piano.antN || 1)) || 1)) };
}
// v4.42: quota dell'anticipo (anche a rate: da piano.quota per antN quote) del piano con rate automatiche
export function quotaAnticipo(r: Rate | null, quota: number): boolean {
  return !!(r && r.accontoC > 0 && quota >= r.quota && quota < r.quota + r.antN);
}
// v4.42: scadenze dei servizi pagati a parte (indici 900–999, come SPA_Q0 nell'app): incassi propri, mai quelli dell'ordine
export const SPA_Q0 = 900;
export const quotaServizi = (quota: number) => Number(quota) >= SPA_Q0 && Number(quota) <= 999;
export const ogniTesto = (ogni: number) => ogni === 1 ? 'ogni mese' : `ogni ${ogni} mesi`;
// link delle rate: cosa si paga oggi e cosa viene addebitato dopo (le stesse parole nell'app)
// rate (vendita, femminile) o canoni (noleggio, maschile)
export const parole = (canoni: boolean) => canoni
  ? { pl: 'canoni', sg: 'canone', Pl: 'Canoni', dei: 'dei', add: 'addebitati', ciascuno: 'ciascuno', primo: 'il primo', dal: (a: number, b: number) => `dal ${a} al ${b}`, dopo: (n: number) => `dopo il canone ${n}` }
  : { pl: 'rate', sg: 'rata', Pl: 'Rate', dei: 'delle', add: 'addebitate', ciascuno: 'ciascuna', primo: 'la prima', dal: (a: number, b: number) => `dalla ${a} alla ${b}`, dopo: (n: number) => `dopo la rata ${n}` };
export function testoRate(c: Ctx, r: Rate, modo: string): string {
  const ogni = ogniTesto(r.ogni), giro = r.ogni === 1 ? 'un mese' : `${r.ogni} mesi`, w = parole(r.canoni);
  const cent = r.centC > 0 ? ` (con ${eur(r.centC)} di arrotondamento del piano)` : '';
  const acc = r.accontoC > 0 ? (r.antN > 1 ? ` L'anticipo di ${eur(r.accontoC)} si paga in ${r.antN} quote, ognuna con il suo link.` : ` L'anticipo di ${eur(r.accontoC)} si paga con il suo link.`) : '';
  if (modo === 'subito') {
    return `${c.intro} Oggi: ${w.sg} 1 di ${r.n}, ${eur(r.rataC + r.centC)}${cent}. Poi: ${w.pl} ${w.dal(2, r.n)}, ${eur(r.rataC)} ${w.ciascuno}, ${w.add} in automatico con lo stesso metodo ${ogni} a partire da ${giro} dopo questo pagamento; ${w.dopo(r.n)} gli addebiti si fermano da soli.${acc} Importi IVA inclusa.`.slice(0, 1200);
  }
  const prima = r.centC > 0 ? ` (${w.primo} ${eur(r.rataC + r.centC)}, con ${eur(r.centC)} di arrotondamento del piano)` : '';
  const prova = modo === 'prova' ? ` Stripe chiama "giorni gratis" l'attesa fino alla prima scadenza: non è uno sconto.` : '';
  return `${c.intro} Oggi: nessun addebito, si autorizza l'addebito automatico.${acc} Poi: ${r.n} ${w.pl} da ${eur(r.rataC)}${prima}, ${w.add} con lo stesso metodo ${ogni} a partire dal ${dataIt(isoDi(unixGiorno(r.prima)))}; ${w.dopo(r.n)} gli addebiti si fermano da soli.${prova} Importi IVA inclusa.`.slice(0, 1200);
}
// link dell'anticipo (la parola del documento): cosa segue dopo il pagamento
export function testoDopoAcconto(r: Rate, centAcconto = 0): string {
  return `${centAcconto > 0 ? `L'anticipo comprende ${eur(centAcconto)} di arrotondamento del piano. ` : ''}Subito dopo si attiva l'addebito automatico ${parole(r.canoni).dei} ${r.n} ${parole(r.canoni).pl} da ${eur(r.rataC)} ${ogniTesto(r.ogni)}, dal ${dataIt(r.prima)}.`;
}
// v4.36: abbonamento senza scadenza. Il piano vale solo se coincide con il documento (righe con rinnovo tacito, payload.abb):
// cadenza nel vincolo (l'annuale si paga a mesi), numero di canoni del vincolo, canone dopo il vincolo uguale a quello del contratto
export type Continuo = { nV: number; ogniV: number; importoV: number; ogniR: number; importoR: number; vincolo: number; preavviso: number };
export function continuoDi(piano: any, d: any): Continuo | null {
  if (piano?.modello !== 'continuo') return null;
  const pl = d?.payload || {}, ab = pl.abb;
  if (!ab || typeof ab !== 'object' || pl.pay?.mode === 'noleggio') return null;
  if (!(pl.sw || []).some((r: any) => r && r.rinnovo === 'tacito' && (r.tipo === 'Abbonamento' || r.tipo === 'Annuale'))) return null;
  const cad = Number(ab.cad), vin = Number(ab.vincolo), g = Number(ab.preavviso ?? 60);
  if (![1, 2, 3, 12].includes(cad) || ![12, 24, 36].includes(vin)) return null;
  const ogniV = cad === 12 ? 1 : cad, r = (Array.isArray(piano.ricorrenti) ? piano.ricorrenti : [])[0] || {}, rin = piano.rinnovo || {};
  if ((piano.ricorrenti || []).length !== 1 || r.intervallo !== 'month' || Number(r.ogni || 1) !== ogniV || Number(r.periodi) !== vin / ogniV || !(Number(r.importoC) > 0)) return null;
  if (Number(rin.ogni) !== cad || !(Number(ab.canC) > 0) || Number(rin.importoC) !== Number(ab.canC)) return null;
  return { nV: vin / ogniV, ogniV, importoV: Number(r.importoC), ogniR: cad, importoR: Number(ab.canC), vincolo: vin, preavviso: g >= 0 && g <= 365 ? g : 60 };
}
const ogniR = (n: number) => n === 12 ? 'ogni anno' : ogniTesto(n);
// testo del Checkout: cosa si paga oggi, nel vincolo e dopo
export function testoContinuo(c: Ctx, co: Continuo, unaC = 0): string {
  const oggi = unaC > 0 ? `importo una tantum ${eur(unaC)} + canone 1 di ${co.nV} ${eur(co.importoV)}, totale ${eur(unaC + co.importoV)}` : `canone 1 di ${co.nV}, ${eur(co.importoV)}`;
  return `${c.intro} Oggi: ${oggi}. Poi: canoni dal 2 al ${co.nV}, ${eur(co.importoV)} ciascuno, addebitati in automatico con lo stesso metodo ${ogniTesto(co.ogniV)} (vincolo minimo di ${co.vincolo} mesi). Dopo il vincolo l'abbonamento si rinnova ${ogniR(co.ogniR)} a ${eur(co.importoR)}, fino alla disdetta con preavviso di ${co.preavviso} giorni. Importi IVA inclusa.`.slice(0, 1200);
}
// fine del contratto dopo una disdetta ricevuta il giorno «richiesta» (aaaa-mm-gg): la prima scadenza del vincolo o di un
// rinnovo, contata dall'ancora in mesi di calendario, che cade almeno «preavviso» giorni dopo. Mai prima della fine del vincolo.
// Stessa regola dell'app (sfFine): la data restituita è il primo giorno non più coperto.
export function fineDisdettaUnix(ancora: number, vincolo: number, ogni: number, preavviso: number, richiesta: string): number {
  const minimo = unixGiorno(richiesta) + Math.max(0, preavviso) * 86400;
  if (!isFinite(minimo) || !(ancora > 0)) return NaN;
  for (let k = 0; k < 600; k++) { const b = aggiungi(ancora, 'month', vincolo + k * ogni); if (b >= minimo) return b; }
  return NaN;
}
// v4.42: canoni adeguati (rinnovi.canoni) in ordine di decorrenza; solo quelli validi
export type Canone = { dal: string; importo: number; avviso: string };
export function canoniDi(rin: any): Canone[] {
  const L = Array.isArray(rin?.canoni) ? rin.canoni : [];
  return L.map((e: any) => ({ dal: String(e?.dal || '').slice(0, 10), importo: Number(e?.importo_c), avviso: String(e?.avviso_il || '').slice(0, 10) }))
    .filter((e: Canone) => /^\d{4}-\d{2}-\d{2}$/.test(e.dal) && e.importo > 0).sort((a: Canone, b: Canone) => a.dal.localeCompare(b.dal));
}
// inizio del periodo di rinnovo che cade nel giorno «dal» (aaaa-mm-gg), contato dall'ancora; NaN se non è un confine
export function confineUnix(ancora: number, vincolo: number, ogni: number, dal: string): number {
  for (let k = 0; k < 600; k++) { const b = aggiungi(ancora, 'month', vincolo + k * ogni), d = isoDi(b); if (d === dal) return b; if (d > dal) break; }
  return NaN;
}
// fine dopo una disdetta, con l'eccezione ISTAT dell'art. 4: disdetta fra l'avviso e la decorrenza → fine alla decorrenza
export function fineContinuoUnix(ancora: number, co: Continuo, richiesta: string, canoni: Canone[]): number {
  let fine = fineDisdettaUnix(ancora, co.vincolo, co.ogniR, co.preavviso, richiesta);
  for (const e of canoni) {
    if (!e.avviso || e.avviso > richiesta || richiesta > e.dal) continue;
    const b = confineUnix(ancora, co.vincolo, co.ogniR, e.dal);
    if (isFinite(b) && (!isFinite(fine) || b < fine)) fine = b;
  }
  return fine;
}
// cambi di prezzo futuri: passaggio all'annuale alla fine del vincolo e adeguamenti ISTAT. Importo = canone in vigore in quel
// momento. Niente dopo la fine (disdetta). Un cambio per data, in ordine.
export type Cambio = { t: number; importo: number; annuale: boolean; passaggio: boolean };
export function cambiContinuo(ancora: number, co: Continuo, canoni: Canone[], ora: number, fineU: number | null): Cambio[] {
  const fineV = aggiungi(ancora, 'month', co.vincolo), annuale = co.ogniR !== co.ogniV, out: Cambio[] = [];
  const inVigore = (d: string) => { let c = co.importoR; for (const e of canoni) if (e.dal <= d) c = e.importo; return c; };
  if (annuale && ora < fineV) out.push({ t: fineV, importo: inVigore(isoDi(fineV)), annuale: true, passaggio: true });
  for (const e of canoni) {
    const t = confineUnix(ancora, co.vincolo, co.ogniR, e.dal);
    if (!isFinite(t) || t <= ora) continue;
    const g = out.find((x) => x.t === t);
    if (g) g.importo = inVigore(e.dal); else out.push({ t, importo: inVigore(e.dal), annuale, passaggio: false });
  }
  return out.filter((x) => !(fineU && x.t >= fineU)).sort((a, b) => a.t - b.t);
}
export function testoCondizioni(app: string, c: Ctx): string {
  return `Accetto le [condizioni generali di fornitura](${app}termini.html) di Lotus Pecas Italia S.r.l. per la ${c.rif.charAt(0).toLowerCase()}${c.rif.slice(1)}.`;
}
// impronta dei dati della sessione: una sessione aperta si riusa solo se l'impronta è la stessa
export async function firmaSessione(params: Record<string, unknown>): Promise<string> {
  const { success_url: _s, cancel_url: _c, ...resto } = params as any;
  const h = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(JSON.stringify(resto)));
  return [...new Uint8Array(h)].slice(0, 8).map((x) => x.toString(16).padStart(2, '0')).join('');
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
    // v4.26: nel piano con rate automatiche il link dell'anticipo (rata 0) convive con quello delle rate
    const rr = rateDi(p.piano);
    // v4.42: anche le quote dell'anticipo a rate e i link dei servizi pagati a parte (incassi propri)
    if ((await db.quote(p.doc_id)).some((q) => !quotaAnticipo(rr, Number(q.quota)) && !quotaServizi(Number(q.quota)) && ['link_aperto', 'in_elaborazione', 'pagato'].includes(q.stato))) return torna('errore', token, 'rate');
    const imp = (await db.impostazioni('stripe')) || {};
    if (!imp.on) return torna('errore', token, 'modulo');
    const d = await db.documento(p.doc_id);
    // v4.17: la richiesta di pagamento diretta (PG-) si paga appena inviata; l'ordine solo dopo la firma
    const richiesta = d?.tipo === 'pagamento';
    if (!d || (richiesta ? d.status !== 'inviato' : d.status !== 'firmato')) return torna('errore', token, richiesta ? 'richiesta' : 'firma');
    // il metodo non si controlla qui: il pagamento esiste solo se pagamento_prepara l'ha validato
    // (dalla v4.5 anche per documenti firmati con altro metodo: link creato dopo la firma)
    const piano = p.piano || {};
    const ric: any[] = Array.isArray(piano.ricorrenti) ? piano.ricorrenti : [];
    const numero = d.numero || d.payload?.head?.numero || p.doc_id;
    const c = contesto(d, numero, richiesta);
    const metodi: string[] = [];
    if (imp.sepa !== false) metodi.push('sepa_debit');
    if (imp.carta !== false && Number(piano.primoC || 0) <= Number(imp.carta_max || 0) * 100) metodi.push('card');
    if (!metodi.length) return torna('errore', token, 'metodi');
    if (piano.modello === 'abbonamento') {
      if (!rr) return torna('errore', token, 'importo');
      return await pagaRate(p, token, d, c, rr, metodi, numero, richiesta, imp);
    }
    // v4.36: abbonamento senza scadenza, solo se il piano coincide con il documento firmato
    const co = piano.modello === 'continuo' ? continuoDi(piano, d) : null;
    if (piano.modello === 'continuo' && !co) return torna('errore', token, 'importo');
    const unaC = Number(piano.unaTantumC) > 0 ? Number(piano.unaTantumC) : 0;
    const righe: any[] = [];
    if (unaC) righe.push({ quantity: 1, price_data: { currency: 'eur', unit_amount: unaC,
      product_data: { name: `Importo una tantum · ${c.rif}`.slice(0, 250), description: conCliente('IVA inclusa', c).slice(0, 500) } } });
    ric.forEach((r) => {
      const anno = r.intervallo === 'year', n = Number(r.periodi || 0);
      righe.push({ quantity: 1, price_data: { currency: 'eur', unit_amount: Number(r.importoC),
        recurring: co ? { interval: 'month', interval_count: co.ogniV } : { interval: anno ? 'year' : 'month' },
        product_data: { name: `${String(r.nome || 'Canone').slice(0, 120)} · ${c.rif}`.slice(0, 250),
          description: conCliente(co ? `Canone ${ogniTesto(co.ogniV)} da ${eur(Number(r.importoC))} IVA inclusa, ${co.nV} nel vincolo di ${co.vincolo} mesi; poi ${eur(co.importoR)} ${ogniR(co.ogniR)} fino alla disdetta`
            : `${n} ${periodi(anno, n)} da ${eur(Number(r.importoC))} IVA inclusa`, c).slice(0, 500) } } });
    });
    if (!righe.length) return torna('errore', token, 'importo');
    const meta = { doc_id: p.doc_id, numero, origine: 'copia-commissioni' };
    const em = emailCliente(d.payload?.cli);
    const params: Record<string, unknown> = {
      mode: ric.length ? 'subscription' : 'payment',
      line_items: righe,
      allowed_payment_method_types: metodi, // endive: payment_method_types non più accettato
      client_reference_id: p.doc_id,
      metadata: meta,
      locale: 'it',
      success_url: APP + '?pagamento=ok' + (co ? '&v=continuo' : '') + '&p=' + token,
      cancel_url: APP + '?pagamento=annullato&p=' + token,
      customer_email: em.email || undefined,
      wallet_options: { link: { display: imp.link === true ? 'auto' : 'never' } },
    };
    const testi: Record<string, unknown> = { after_submit: { message: LP_DATI } };
    if (ric.length) {
      const r0 = ric[0], n0 = Number(r0.periodi || 0);
      params.subscription_data = co
        ? { metadata: { ...meta, modello: 'continuo', vincolo: String(co.vincolo), ogni: String(co.ogniR), preavviso: String(co.preavviso) },
            description: `${c.rif} · abbonamento senza scadenza, vincolo ${co.vincolo} mesi` }
        : { metadata: meta, description: `${c.rif} · ${n0} ${periodi(r0.intervallo === 'year', n0)}` };
      // il consenso al riutilizzo del metodo lo mostra Stripe; qui il collegamento all'ordine firmato (o alla richiesta)
      testi.submit = { message: co ? testoContinuo(c, co, unaC) : testoCanoni(c, ric, unaC) };
    } else {
      params.customer_creation = 'always';
      params.payment_intent_data = { metadata: meta, description: `${c.rif} · importo una tantum` };
      testi.submit = { message: testoUnico(c, unaC) };
    }
    // v4.17: senza un ordine firmato, il cliente accetta le condizioni generali nel Checkout
    if (richiesta) {
      params.consent_collection = { terms_of_service: 'required' };
      testi.terms_of_service_acceptance = { message: testoCondizioni(APP, c) };
    }
    params.custom_text = testi;
    const firma = await firmaSessione(params);
    // sessione ancora valida per almeno 10 minuti e creata con gli stessi dati: si riusa
    let sostituita = '';
    if (p.sessione && p.sessione_url && p.stato === 'link_aperto' && new Date(p.sessione_scade).getTime() > Date.now() + 600000) {
      const v = await sessioneValida(p.sessione, firma);
      if (v === 'riusa') return redirect(p.sessione_url);
      if (v === 'completa') return torna('gia', token);
      sostituita = p.sessione;
    }
    params.metadata = { ...meta, firma };
    // solo in modalità test e con impostazione test_clock: cliente legato a un test clock (rinnovi simulati)
    let clock = '';
    if (TEST && imp.test_clock === true) {
      const tc = await stripeApi(KEY, 'test_helpers/test_clocks', { frozen_time: Math.floor(Date.now() / 1000), name: c.rif.slice(0, 300) }, 'POST', f);
      const cu = await stripeApi(KEY, 'customers', { email: params.customer_email, test_clock: tc.id, metadata: meta }, 'POST', f);
      clock = tc.id; params.customer = cu.id; params.customer_email = undefined; delete params.customer_creation;
    }
    let s: any;
    try { s = await stripeApi(KEY, 'checkout/sessions', params, 'POST', f, `sess-${token}-${firma}-${clock}-${Math.floor(Date.now() / 60000)}`); }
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
    await db.evento(p.doc_id, 'pagamento_link_aperto', { sessione: s.id, metodi, email: em.fonte, ...(sostituita ? { sostituita } : {}) });
    return redirect(s.url);
  }

  // ---- v4.25: una sessione aperta si riusa solo se è stata creata con gli stessi dati ----
  // dati diversi (email corretta, testi nuovi, importo): la vecchia scade e se ne crea una nuova.
  // In caso di dubbio (Stripe non risponde, scadenza non riuscita) si riusa: mai due sessioni aperte insieme.
  async function sessioneValida(id: string, firma: string): Promise<'riusa' | 'nuova' | 'completa'> {
    let s: any;
    try { s = await stripeApi(KEY, 'checkout/sessions/' + encodeURIComponent(id), undefined, 'GET', f); }
    catch (_) { return 'riusa'; }
    if (s?.status === 'complete') return 'completa';
    if (s?.status !== 'open') return 'nuova';
    if (s?.metadata?.firma === firma) return 'riusa';
    try { const x = await stripeApi(KEY, 'checkout/sessions/' + encodeURIComponent(id) + '/expire', {}, 'POST', f); return x?.status === 'expired' ? 'nuova' : 'riusa'; }
    catch (_) { return 'riusa'; }
  }

  // ---- v4.26: link delle rate con addebito automatico (Piano Rateale, modello 'abbonamento') ----
  async function pagaRate(p: any, token: string, d: any, c: Ctx, r: Rate, metodi: string[], numero: string, richiesta: boolean, imp: any): Promise<Response> {
    const av = avvioRate(r.prima, r.ogni);
    const ogni = ogniTesto(r.ogni), w = parole(r.canoni);
    const meta = { doc_id: p.doc_id, numero, origine: 'copia-commissioni', modello: 'abbonamento' };
    const righe: any[] = [{ quantity: 1, price_data: { currency: 'eur', unit_amount: r.rataC,
      recurring: { interval: 'month', interval_count: r.ogni },
      product_data: { name: `${w.Pl} · ${c.rif}`.slice(0, 250),
        description: conCliente(`${r.n} ${w.pl} da ${eur(r.rataC)} ${ogni} IVA inclusa`, c).slice(0, 500) } } }];
    // centesimi di arrotondamento senza anticipo: con la prima rata. Oggi solo se la prima rata si paga oggi
    // (Stripe non ammette voci una tantum con proration_behavior none); altrimenti sulla prima fattura (webhook).
    if (r.centC > 0 && av.modo === 'subito') righe.push({ quantity: 1, price_data: { currency: 'eur', unit_amount: r.centC,
      product_data: { name: `Arrotondamento del piano · ${c.rif}`.slice(0, 250), description: conCliente(`IVA inclusa, con ${r.canoni ? 'il canone' : 'la rata'} 1`, c).slice(0, 500) } } });
    const sd: Record<string, unknown> = { metadata: meta, description: `${c.rif} · ${r.n} ${w.pl} ${ogni}`.slice(0, 500) };
    if (av.modo === 'ancora') { sd.billing_cycle_anchor = av.t; sd.proration_behavior = 'none'; }
    else if (av.modo === 'prova') sd.trial_end = av.t;
    const em = emailCliente(d.payload?.cli);
    const params: Record<string, unknown> = {
      mode: 'subscription',
      line_items: righe,
      allowed_payment_method_types: metodi,
      client_reference_id: p.doc_id,
      metadata: meta,
      locale: 'it',
      success_url: APP + '?pagamento=ok&v=rate&p=' + token,
      cancel_url: APP + '?pagamento=annullato&p=' + token,
      customer_email: em.email || undefined,
      wallet_options: { link: { display: imp.link === true ? 'auto' : 'never' } },
      subscription_data: sd,
    };
    const testi: Record<string, unknown> = { submit: { message: testoRate(c, r, av.modo) }, after_submit: { message: LP_DATI } };
    if (richiesta) {
      params.consent_collection = { terms_of_service: 'required' };
      testi.terms_of_service_acceptance = { message: testoCondizioni(APP, c) };
    }
    params.custom_text = testi;
    const firma = await firmaSessione(params);
    let sostituita = '';
    if (p.sessione && p.sessione_url && p.stato === 'link_aperto' && new Date(p.sessione_scade).getTime() > Date.now() + 600000) {
      const v = await sessioneValida(p.sessione, firma);
      if (v === 'riusa') return redirect(p.sessione_url);
      if (v === 'completa') return torna('gia', token);
      sostituita = p.sessione;
    }
    params.metadata = { ...meta, firma };
    let clock = '';
    if (TEST && imp.test_clock === true) {
      const tc = await stripeApi(KEY, 'test_helpers/test_clocks', { frozen_time: Math.floor(Date.now() / 1000), name: c.rif.slice(0, 300) }, 'POST', f);
      const cu = await stripeApi(KEY, 'customers', { email: params.customer_email, test_clock: tc.id, metadata: meta }, 'POST', f);
      clock = tc.id; params.customer = cu.id; params.customer_email = undefined;
    }
    let s: any;
    try { s = await stripeApi(KEY, 'checkout/sessions', params, 'POST', f, `sessr-${token}-${firma}-${clock}-${Math.floor(Date.now() / 60000)}`); }
    catch (e) {
      const m = String((e as Error).message || e);
      if (richiesta && /terms of service|terms_of_service/i.test(m)) {
        await db.evento(p.doc_id, 'pagamento_avviso', { errore: 'Condizioni di vendita non impostate su Stripe (Dettagli pubblici → Termini di servizio): ' + m.slice(0, 300) });
        return torna('errore', token, 'termini');
      }
      throw e;
    }
    if (clock) await db.evento(p.doc_id, 'pagamento_test_clock', { test_clock: clock });
    await db.aggiorna(p.doc_id, { stato: 'link_aperto', sessione: s.id, sessione_url: s.url,
      sessione_scade: new Date((s.expires_at || Math.floor(Date.now() / 1000) + 86400) * 1000).toISOString() });
    await db.evento(p.doc_id, 'pagamento_link_aperto', { sessione: s.id, metodi, email: em.fonte, rate: r.n, ogni: r.ogni, avvio: av.modo,
      prima: isoDi(av.t), ...(sostituita ? { sostituita } : {}) });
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
    // v4.26: salvo l'anticipo del piano con rate automatiche, che convive con il link delle rate
    // v4.42: le scadenze dei servizi pagati a parte non dipendono dal link dell'ordine e contano i loro incassi
    const spa = quotaServizi(Number(q.quota));
    if (spa && ((d.tipo || 'ordine') !== 'ordine' || d.payload?.spa?.met !== 'stripe')) return torna('errore', token, 'link');
    const x = spa ? null : await db.pagamento({ doc: q.doc_id });
    const rr = x ? rateDi(x.piano) : null;
    const anticipo = !spa && quotaAnticipo(rr, Number(q.quota));
    if (x && x.stato !== 'annullato' && !anticipo) return torna('errore', token, 'link');
    // pagato l'anticipo, la pagina di ritorno apre il link delle rate (se non è già avviato); anticipo a rate: dopo la prima quota (decisione del 18/12)
    const poi = anticipo && rr && Number(q.quota) === rr.quota && x && ['da_pagare', 'link_aperto', 'fallito'].includes(x.stato) ? '&poi=' + x.token : '';
    // quanto resta della rata: incassi del documento (anche registrati a mano) contro le rate fino a questa; servizi: i loro incassi
    const gia = spa ? await db.incassatoSpa(q.doc_id) : await db.incassato(q.doc_id);
    const importo = Math.min(Number(q.importo_c), Number(q.coperto_c) - gia);
    if (importo <= 0) {
      await db.aggiornaQuota(q.doc_id, q.quota, { stato: 'annullato', sessione_url: null, sessione_scade: null });
      return torna('gia', token);
    }
    const numero = d.numero || d.payload?.head?.numero || q.doc_id;
    const c = contesto(d, numero, richiesta);
    const voce = String(q.voce || (spa ? 'Servizi pagati a parte' : 'Rata ' + (Number(q.quota) + 1))).slice(0, 80);
    const metodi: string[] = [];
    if (imp.sepa !== false) metodi.push('sepa_debit');
    if (imp.carta !== false && importo <= Number(imp.carta_max || 0) * 100) metodi.push('card');
    if (!metodi.length) return torna('errore', token, 'metodi');
    const meta = { doc_id: q.doc_id, quota: String(q.quota), numero, origine: 'copia-commissioni' };
    const em = emailCliente(d.payload?.cli);
    const scad = dataIt(q.scadenza);
    const params: Record<string, unknown> = {
      mode: 'payment',
      line_items: [{ quantity: 1, price_data: { currency: 'eur', unit_amount: importo,
        product_data: { name: `${voce}${scad ? ' · scadenza ' + scad : ''} · ${c.rif}`.slice(0, 250), description: conCliente('IVA inclusa', c).slice(0, 500) } } }],
      allowed_payment_method_types: metodi,
      client_reference_id: q.doc_id,
      metadata: meta,
      locale: 'it',
      success_url: APP + '?pagamento=ok&p=' + token + poi,
      cancel_url: APP + '?pagamento=annullato&p=' + token,
      customer_email: em.email || undefined,
      customer_creation: 'always',
      payment_intent_data: { metadata: meta, description: `${c.rif} · ${voce}` },
      wallet_options: { link: { display: imp.link === true ? 'auto' : 'never' } },
    };
    let msg = testoRata(c, voce, scad, importo, Number(q.importo_c));
    if (anticipo && rr) {
      const resto = msg.replace(/ Nessun addebito automatico: ogni altra scadenza si paga dal suo link\.$/, '');
      // v4.42: le quote dopo la prima non riattivano niente: le rate sono già (o si attivano) dal link della prima
      msg = (Number(q.quota) === rr.quota ? resto + ' ' + testoDopoAcconto(rr, Number(x?.piano?.arrotondamentoC || 0))
        : resto + ` Le ${parole(rr.canoni).pl} si pagano con l'addebito automatico attivato dopo la prima quota dell'anticipo.`).slice(0, 1200);
    }
    const testi: Record<string, unknown> = { submit: { message: msg }, after_submit: { message: LP_DATI } };
    if (richiesta) {
      params.consent_collection = { terms_of_service: 'required' };
      testi.terms_of_service_acceptance = { message: testoCondizioni(APP, c) };
    }
    params.custom_text = testi;
    const firma = await firmaSessione(params);
    // sessione ancora valida per almeno 10 minuti e creata con gli stessi dati (importo compreso): si riusa
    let sostituita = '';
    if (q.sessione && q.sessione_url && q.stato === 'link_aperto' && new Date(q.sessione_scade).getTime() > Date.now() + 600000) {
      const v = await sessioneValida(q.sessione, firma);
      if (v === 'riusa') return redirect(q.sessione_url);
      if (v === 'completa') return torna('gia', token);
      sostituita = q.sessione;
    }
    params.metadata = { ...meta, firma };
    let s: any;
    try { s = await stripeApi(KEY, 'checkout/sessions', params, 'POST', f, `sessq-${token}-${importo}-${firma}-${Math.floor(Date.now() / 60000)}`); }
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
    await db.evento(q.doc_id, 'pagamento_link_aperto', { sessione: s.id, metodi, quota: q.quota, voce, importo_c: importo, email: em.fonte, ...(sostituita ? { sostituita } : {}) });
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
        canone_c: Number(it.price?.unit_amount ?? it.plan?.amount ?? 0), intervallo: it.price?.recurring?.interval || it.plan?.interval || '',
        ogni: Number(it.price?.recurring?.interval_count || it.plan?.interval_count || 1), prova_fino: quandoIso(sub?.status === 'trialing' ? sub?.trial_end : null) };
      const inv = await stripeApi(KEY, 'invoices?subscription=' + encodeURIComponent(p.stripe_sub) + '&limit=50', undefined, 'GET', f);
      out.pagamenti = (inv?.data || []).map((i: any) => ({ id: i.id, numero: i.number || '',
        data: quandoIso(i.status_transitions?.paid_at || i.created), importo_c: Number(i.status === 'paid' ? i.amount_paid : i.amount_due),
        stato: i.status, voce: i.billing_reason === 'subscription_create' ? 'primo' : canoneFattura(i, p.abbonamento) ? 'canone' : String(i.billing_reason || ''),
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

  // ---- v4.26: abbonamento di un addebito (rimborsi e contestazioni delle fatture delle rate) ----
  async function subDaPi(pi: string): Promise<string> {
    try {
      const l = await stripeApi(KEY, 'invoice_payments?payment[type]=payment_intent&payment[payment_intent]=' + encodeURIComponent(pi) + '&limit=1&expand[]=data.invoice', undefined, 'GET', f);
      const inv = l?.data?.[0]?.invoice;
      const i = inv && typeof inv === 'object' ? inv : inv ? await stripeApi(KEY, 'invoices/' + encodeURIComponent(String(inv)), undefined, 'GET', f) : null;
      return String(i?.parent?.subscription_details?.subscription || i?.subscription || '');
    } catch (_) { return ''; }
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
    let p = docMeta ? await db.pagamento({ doc: docMeta })
      : subId ? await db.pagamento({ sub: subId }) : piId ? await db.pagamento({ pi: piId }) : null;
    // v4.26: rimborso o contestazione di una fattura dell'abbonamento (rate, canoni): l'addebito non porta i nostri
    // metadati, si risale all'abbonamento dal pagamento della fattura
    if (!p && piId && KEY && /^charge\.(refunded|dispute\.created)$/.test(String(ev.type))) { const s = await subDaPi(piId); if (s) p = await db.pagamento({ sub: s }); }
    if (!p) return json({ ok: true, ignorato: 'nessun pagamento collegato' });
    const rr = rateDi(p.piano);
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
        // v4.26: rate con la prima più avanti (ancora o prova): oggi nessun addebito, il link è completato
        const zero = !(Number(o.amount_total || 0) > 0);
        if (o.payment_status === 'paid' || o.payment_status === 'no_payment_required') {
          patch.stato = 'pagato'; patch.incassato_c = Number(p.incassato_c || 0) + Number(o.amount_total || 0);
          azione = rr && zero ? 'abbonamento_attivato' : 'pagamento_ricevuto';
          if (!(rr && zero)) patch.incassato_il = quando;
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
          // v4.26: con il periodo di prova l'ancora è la fine della prova (data della prima rata)
          try { const sub = await stripeApi(KEY, 'subscriptions/' + o.subscription, undefined, 'GET', f); ancora = Math.max(Number(sub.billing_cycle_anchor || 0), Number(sub.trial_end || 0)) || Number(sub.start_date || ancora); }
          catch (e) { await db.evento(p.doc_id, 'pagamento_avviso', { errore: 'ancora: ' + String((e as Error).message || e) }); }
          // v4.36: abbonamento senza scadenza: nessuna data di chiusura (se il piano non coincide con il documento, si chiude come prima)
          const co = p.piano?.modello === 'continuo' ? continuoDi(p.piano, await db.documento(p.doc_id)) : null;
          if (p.piano?.modello === 'continuo' && !co) await db.evento(p.doc_id, 'pagamento_avviso', { errore: 'Abbonamento senza scadenza: il piano non coincide con il documento, impostata la chiusura alla fine del vincolo.' });
          if (co) await avviaContinuo(p, o.subscription, ancora, co, ab);
          else {
          // v4.26: N periodi di interval_count mesi (rate ogni 2 o 3 mesi)
          const fine = aggiungi(ancora, ric[0].intervallo, Number(ric[0].periodi) * Math.max(1, Number(ric[0].ogni || 1)));
          try { await stripeApi(KEY, 'subscriptions/' + o.subscription, { cancel_at: fine, proration_behavior: 'none' }, 'POST', f); }
          catch (e) { await db.evento(p.doc_id, 'pagamento_avviso', { errore: String((e as Error).message || e) }); }
          Object.assign(ab, { stato: 'attivo', periodi: Number(ric[0].periodi), pagati: 0, fine: new Date(fine * 1000).toISOString() });
          }
          if (patch.stato === 'pagato' && !(rr && zero)) ab.pagati = 1;
          if (rr) {
            Object.assign(ab, { modello: 'abbonamento', ogni: rr.ogni, prima: isoDi(ancora), fatture: [] as any[] });
            if (!zero && o.invoice) ab.fatture = [{ f: o.invoice, rata: 1, c: Number(o.amount_total || 0), il: quando.slice(0, 10), pagata: patch.stato === 'pagato' }];
            // senza anticipo i centesimi vanno sulla prima rata: se oggi non si è pagato nulla, voce sulla prima fattura
            if (rr.centC > 0 && zero && o.customer) {
              try {
                await stripeApi(KEY, 'invoiceitems', { customer: o.customer, subscription: o.subscription, amount: rr.centC, currency: 'eur',
                  description: `Arrotondamento del piano · ${p.doc_id}`, metadata: { doc_id: p.doc_id, origine: 'copia-commissioni' } }, 'POST', f, `cent-${o.subscription}`);
                ab.centesimi = rr.centC;
              } catch (e) { await db.evento(p.doc_id, 'pagamento_avviso', { errore: 'centesimi sulla prima rata non aggiunti: ' + String((e as Error).message || e) }); }
            }
          }
        }
        break;
      }
      case 'checkout.session.async_payment_succeeded':
        patch.stato = 'pagato'; patch.incassato_c = Number(p.incassato_c || 0) + Number(o.amount_total || 0); azione = 'pagamento_ricevuto';
        patch.incassato_il = quando;
        if (ab.periodi) ab.pagati = Math.max(1, Number(ab.pagati || 0));
        if (rr && o.invoice) ab.fatture = [{ f: o.invoice, rata: 1, c: Number(o.amount_total || 0), il: quando.slice(0, 10), pagata: true }];
        break;
      case 'checkout.session.async_payment_failed':
        patch.stato = 'fallito'; azione = 'pagamento_fallito'; break;
      case 'checkout.session.expired':
        if (p.stato === 'link_aperto' && p.sessione === o.id) { patch.stato = 'da_pagare'; patch.sessione = null; patch.sessione_url = null; patch.sessione_scade = null; }
        azione = 'pagamento_link_scaduto'; break;
      case 'invoice.paid':
        if (canoneFattura(o, ab)) {
          ab.pagati = Number(ab.pagati || 0) + 1; ab.stato = 'attivo';
          // pagata fuori Stripe (v4.11): amount_paid può essere 0, conta l'importo della fattura
          const importo = o.paid_out_of_band ? Number(o.amount_due || o.total || 0) : Number(o.amount_paid || 0);
          patch.incassato_c = Number(p.incassato_c || 0) + importo; azione = o.paid_out_of_band ? 'canone_pagato_fuori_stripe' : 'canone_pagato';
          patch.incassato_il = o.status_transitions?.paid_at ? new Date(Number(o.status_transitions.paid_at) * 1000).toISOString() : quando;
          // v4.26: ogni rata è una fattura dell'abbonamento
          if (rr) { azione = o.paid_out_of_band ? 'rata_pagata_fuori_stripe' : 'rata_pagata';
            ab.fatture = [...(Array.isArray(ab.fatture) ? ab.fatture : []), { f: o.id, rata: Number(ab.pagati), c: importo, il: String(patch.incassato_il).slice(0, 10), pagata: true }].slice(-120); }
        } else return json({ ok: true, ignorato: o.billing_reason });
        break;
      case 'invoice.payment_failed':
        ab.stato = 'insoluto'; azione = 'canone_non_pagato'; break;
      case 'customer.subscription.deleted':
        // v4.36: senza scadenza = concluso solo dopo una disdetta (altrimenti recesso o insoluto)
        ab.stato = ab.modello === 'continuo' ? (ab.disdetta && ab.disdetta.fine ? 'concluso' : 'interrotto')
          : Number(ab.pagati || 0) >= Number(ab.periodi || 0) ? 'concluso' : 'interrotto';
        azione = 'abbonamento_chiuso'; break;
      case 'charge.refunded': {
        // v4.26: addebito di un abbonamento (una rata o un canone): si scala solo quanto rimborsato su quell'addebito
        // (amount_refunded è cumulativo); il link resta attivo per le altre rate
        if (p.stripe_sub) {
          const rim = { ...(ab.rimborsi || {}) }, gia = Number(rim[o.id] || 0), tot = Number(o.amount_refunded || 0), delta = Math.max(0, tot - gia);
          rim[o.id] = tot; ab.rimborsi = rim;
          patch.incassato_c = Math.max(0, Number(p.incassato_c || 0) - delta); azione = 'pagamento_rimborsato';
          await db.evento(p.doc_id, 'pagamento_avviso', { errore: `Rimborsati ${eur(delta)} di un addebito dell'abbonamento (${o.id}): il piano non cambia, verificare le rate.` });
          break;
        }
        if (o.refunded) patch.stato = 'rimborsato';
        patch.incassato_c = Math.max(0, Number(p.incassato_c || 0) - Number(o.amount_refunded || 0)); azione = 'pagamento_rimborsato'; break;
      }
      case 'charge.dispute.created':
        // v4.26: contestazione di un addebito dell'abbonamento: si segnala, il link resta attivo
        if (p.stripe_sub) { ab.contestate = Number(ab.contestate || 0) + 1; azione = 'pagamento_contestato';
          await db.evento(p.doc_id, 'pagamento_avviso', { errore: `Contestato un addebito dell'abbonamento (${o.charge || o.id}, ${eur(Number(o.amount || 0))}): verificare su Stripe.` });
          break; }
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
    let chiuse = 0, giaS: number | null = null;
    for (const q of await db.quote(doc)) {
      // v4.42: i link dei servizi pagati a parte si confrontano con gli incassi dei servizi
      const qs = quotaServizi(Number(q.quota));
      if (qs && giaS === null) giaS = await db.incassatoSpa(doc);
      if (!['da_pagare', 'link_aperto', 'fallito'].includes(q.stato) || (qs ? giaS! : gia) < Number(q.coperto_c)) continue;
      if (q.sessione && KEY) {
        try { await stripeApi(KEY, 'checkout/sessions/' + encodeURIComponent(q.sessione) + '/expire', {}, 'POST', f); }
        catch (e) { const m = String((e as Error).message || e); if (!/expire|status|complete/i.test(m)) throw e; }
      }
      await db.aggiornaQuota(doc, Number(q.quota), { stato: 'annullato', sessione_url: null, sessione_scade: null });
      await db.evento(doc, 'pagamento_link_chiuso', { quota: q.quota, voce: q.voce, motivo: 'rata pagata fuori da Stripe', ...(qs ? { parte: 'servizi' } : {}) });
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
  // ---- v4.26: recesso: l'abbonamento delle rate si chiude subito su Stripe (nessun altro addebito) ----
  async function chiudiAbbonamento(p: any, motivo: string, chi: string): Promise<Response> {
    if (!KEY) return json({ error: 'CONFIG' }, 400);
    if (!p.stripe_sub) return json({ error: 'NESSUN_ABBONAMENTO' }, 409);
    const sub = await stripeApi(KEY, 'subscriptions/' + encodeURIComponent(p.stripe_sub), undefined, 'GET', f);
    if (['canceled', 'incomplete_expired'].includes(String(sub?.status))) return json({ ok: true, chiuso: false, stato: sub.status });
    const r = await stripeApi(KEY, 'subscriptions/' + encodeURIComponent(p.stripe_sub), { cancellation_details: { comment: `Recesso · ${motivo}`.slice(0, 500) } }, 'DELETE', f, `recesso-${p.stripe_sub}`);
    await db.evento(p.doc_id, 'abbonamento_recesso', { abbonamento: p.stripe_sub, motivo: motivo.slice(0, 500), stato: r?.status || '' }, chi);
    return json({ ok: true, chiuso: r?.status === 'canceled' });
  }
  // ---- v4.36: abbonamento senza scadenza ----
  // fattura di un canone: ciclo normale oppure, senza scadenza, il primo canone annuale al cambio di fase (v4.36.1)
  function canoneFattura(i: any, ab: any): boolean {
    if (i?.billing_reason === 'subscription_cycle') return true;
    return ab?.modello === 'continuo' && i?.billing_reason === 'subscription_update' && Number(i.amount_due || i.total || 0) > 0;
  }
  async function avviaContinuo(p: any, subId: string, ancora: number, co: Continuo, ab: Record<string, any>) {
    const fineV = aggiungi(ancora, 'month', co.vincolo);
    Object.assign(ab, { stato: 'attivo', periodi: co.nV, pagati: 0, fine: '', modello: 'continuo', ancora, inizio: isoDi(ancora), ogni: co.ogniV,
      vincolo_fine: isoDi(fineV), rinnovo: { ogni: co.ogniR, importoC: co.importoR } });
    if (co.ogniR !== co.ogniV) {
      try { ab.schedule = await fasiAnnuali(subId, fineV, co, null); }
      catch (e) { await db.evento(p.doc_id, 'pagamento_avviso', { errore: 'Passaggio al canone annuale dopo il vincolo non impostato su Stripe: ' + String((e as Error).message || e) }); }
    }
  }
  // cadenza annuale (nel vincolo a mesi): fase mensile fino alla fine del vincolo, poi annuale con lo stesso prodotto.
  // fineU = fine dopo una disdetta: l'ultima fase termina lì e l'abbonamento si chiude ('cancel'); senza disdetta la fase
  // annuale dura un anno e poi la schedule rilascia l'abbonamento, che resta annuale ('release').
  async function fasiAnnuali(subId: string, fineV: number, co: Continuo, fineU: number | null): Promise<string> {
    const sub = await stripeApi(KEY, 'subscriptions/' + encodeURIComponent(subId), undefined, 'GET', f);
    const sid = typeof sub?.schedule === 'string' ? sub.schedule : (sub?.schedule?.id || '');
    let sch: any = sid ? await stripeApi(KEY, 'subscription_schedules/' + sid, undefined, 'GET', f) : null;
    if (!sch || !['active', 'not_started'].includes(String(sch.status))) sch = await stripeApi(KEY, 'subscription_schedules', { from_subscription: subId }, 'POST', f, `sched-${subId}-${fineV}`);
    const ora = Math.floor(Date.now() / 1000);
    const ph: any[] = Array.isArray(sch.phases) ? sch.phases : [];
    const cur = ph.find((x: any) => Number(x.start_date) <= ora && ora < Number(x.end_date)) || ph[0];
    if (!cur) throw new Error('fase corrente non trovata');
    const voce = (x: any) => ({ price: typeof x.price === 'string' ? x.price : x.price?.id, quantity: Number(x.quantity || 1) });
    const it = sub?.items?.data?.[0] || {}, prodotto = typeof it.price?.product === 'string' ? it.price.product : it.price?.product?.id;
    const mensile = { items: (cur.items || []).map(voce), start_date: Number(cur.start_date), end_date: fineV, proration_behavior: 'none' };
    const annuale: Record<string, unknown> = { items: [{ price_data: { currency: 'eur', product: prodotto, unit_amount: co.importoR, recurring: { interval: 'year' } }, quantity: 1 }],
      billing_cycle_anchor: 'phase_start', proration_behavior: 'none' };
    if (fineU) annuale.end_date = fineU; else annuale.duration = { interval: 'year', interval_count: 1 };
    const phases = fineU && fineU <= fineV ? [mensile] : [mensile, annuale];
    await stripeApi(KEY, 'subscription_schedules/' + sch.id, { phases, end_behavior: fineU ? 'cancel' : 'release', proration_behavior: 'none',
      metadata: { modello: 'continuo', vincolo_fine: isoDi(fineV) } }, 'POST', f);
    return String(sch.id);
  }
  // v4.42: stato voluto su Stripe dopo disdetta, passaggio all'annuale e adeguamenti ISTAT. Senza cambi futuri: niente schedule,
  // la chiusura è cancel_at. Con cambi futuri: fasi della schedule (la prima è quella in corso), l'ultima finisce alla disdetta
  // ('cancel') oppure dura un periodo e poi la schedule si rilascia ('release'). Stessi parametri della v4.36 senza ISTAT.
  async function programma(subId: string, sub: any, co: Continuo, ancora: number, fineU: number | null, canoni: Canone[]): Promise<{ modo: string; schedule?: string }> {
    const ora = Math.floor(Date.now() / 1000), fineV = aggiungi(ancora, 'month', co.vincolo);
    const cambi = cambiContinuo(ancora, co, canoni, ora, fineU);
    const sid = typeof sub?.schedule === 'string' ? sub.schedule : (sub?.schedule?.id || '');
    // annuale ancora nel vincolo (come la v4.36): la fase mensile resta nella schedule fino alla fine del vincolo
    const annualeNelVincolo = co.ogniR !== co.ogniV && ora < fineV;
    if (!cambi.length && !annualeNelVincolo) {
      if (sid) { try { await stripeApi(KEY, 'subscription_schedules/' + sid + '/release', {}, 'POST', f); } catch (_) { /* già rilasciata */ } }
      await stripeApi(KEY, 'subscriptions/' + encodeURIComponent(subId), { cancel_at: fineU ?? '', proration_behavior: 'none' }, 'POST', f);
      return { modo: 'cancel_at' };
    }
    // la chiusura passa alla schedule: una data di chiusura già impostata sull'abbonamento si toglie prima
    if (!sid && sub?.cancel_at) await stripeApi(KEY, 'subscriptions/' + encodeURIComponent(subId), { cancel_at: '', proration_behavior: 'none' }, 'POST', f);
    let sch: any = sid ? await stripeApi(KEY, 'subscription_schedules/' + sid, undefined, 'GET', f) : null;
    if (!sch || !['active', 'not_started'].includes(String(sch.status))) sch = await stripeApi(KEY, 'subscription_schedules', { from_subscription: subId }, 'POST', f, `sched-${subId}-${cambi.map((x) => x.t + ':' + x.importo).join('-')}-${fineU || 0}`);
    const ph: any[] = Array.isArray(sch.phases) ? sch.phases : [];
    const cur = ph.find((x: any) => Number(x.start_date) <= ora && ora < Number(x.end_date)) || ph[0];
    if (!cur) throw new Error('fase corrente non trovata');
    const voce = (x: any) => ({ price: typeof x.price === 'string' ? x.price : x.price?.id, quantity: Number(x.quantity || 1) });
    const it = sub?.items?.data?.[0] || {}, prodotto = typeof it.price?.product === 'string' ? it.price.product : it.price?.product?.id;
    const phases: Record<string, unknown>[] = [{ items: (cur.items || []).map(voce), start_date: Number(cur.start_date), end_date: cambi.length ? cambi[0].t : fineV, proration_behavior: 'none' }];
    cambi.forEach((c, i) => {
      const fase: Record<string, unknown> = { items: [{ price_data: { currency: 'eur', product: prodotto, unit_amount: c.importo,
        recurring: c.annuale ? { interval: 'year' } : { interval: 'month', interval_count: co.ogniR } }, quantity: 1 }], proration_behavior: 'none' };
      if (c.passaggio) fase.billing_cycle_anchor = 'phase_start';
      if (i < cambi.length - 1) fase.end_date = cambi[i + 1].t;
      else if (fineU) fase.end_date = fineU;
      else fase.duration = c.annuale ? { interval: 'year', interval_count: 1 } : { interval: 'month', interval_count: co.ogniR };
      phases.push(fase);
    });
    await stripeApi(KEY, 'subscription_schedules/' + sch.id, { phases, end_behavior: fineU ? 'cancel' : 'release', proration_behavior: 'none',
      metadata: { modello: 'continuo', vincolo_fine: isoDi(fineV) } }, 'POST', f);
    return { modo: 'fasi', schedule: String(sch.id) };
  }
  // disdetta o adeguamento registrati (o annullati) nel database → Stripe (azioni 'disdetta' e 'istat')
  async function applicaDisdetta(p: any, chi: string, azione = 'disdetta'): Promise<Response> {
    if (!KEY) return json({ error: 'CONFIG' }, 400);
    if (!p || p.piano?.modello !== 'continuo' || !p.stripe_sub) return json({ error: 'NESSUN_ABBONAMENTO' }, 409);
    const co = continuoDi(p.piano, await db.documento(p.doc_id));
    if (!co) return json({ error: 'PIANO' }, 409);
    const rin = await db.rinnovo(p.doc_id), canoni = canoniDi(rin);
    const sub = await stripeApi(KEY, 'subscriptions/' + encodeURIComponent(p.stripe_sub), undefined, 'GET', f);
    if (['canceled', 'incomplete_expired'].includes(String(sub?.status))) return json({ error: 'ABBONAMENTO_CHIUSO' }, 409);
    const ab = { ...(p.abbonamento || {}) };
    const ancora = Number(ab.ancora || 0) || Number(sub?.start_date || 0), ora = Math.floor(Date.now() / 1000);
    const richiesta = rin && rin.disdetta_il && rin.fine ? String(rin.disdetta_il).slice(0, 10) : '';
    const fineU = richiesta ? fineContinuoUnix(ancora, co, richiesta, canoni) : null;
    if (fineU !== null && !(fineU > ora + 300)) return json({ error: 'FINE_PASSATA' }, 409);
    const pr = await programma(p.stripe_sub, sub, co, ancora, fineU, canoni);
    if (pr.schedule) ab.schedule = pr.schedule;
    const modo = pr.modo, fine = fineU ? isoDi(fineU) : null, adesso = new Date().toISOString();
    const st: Record<string, unknown> = { ...(rin?.stripe || {}) };
    if (azione === 'istat') st.istat = { ok: true, at: adesso, da: chi, modo, canoni: canoni.map((e) => e.dal + ':' + e.importo) };
    else Object.assign(st, { ok: true, at: adesso, da: chi, modo, cancel_at: fineU ? new Date(fineU * 1000).toISOString() : null });
    const patchR: Record<string, unknown> = { stripe: st };
    if (fine && rin && String(rin.fine || '').slice(0, 10) !== fine) patchR.fine = fine;
    if (rin) await db.aggiornaRinnovo(p.doc_id, patchR);
    if (fine) ab.disdetta = { il: richiesta, fine }; else delete ab.disdetta;
    if (canoni.length) ab.canoni = canoni.map((e) => ({ dal: e.dal, importo_c: e.importo })); else delete ab.canoni;
    await db.aggiorna(p.doc_id, { abbonamento: ab });
    await db.evento(p.doc_id, azione === 'istat' ? 'stripe_istat_applicato' : fine ? 'stripe_disdetta_applicata' : 'stripe_disdetta_tolta',
      azione === 'istat' ? { abbonamento: p.stripe_sub, canoni: canoni.map((e) => ({ dal: e.dal, importo_c: e.importo })), modo } : { abbonamento: p.stripe_sub, fine, modo }, chi);
    return json({ ok: true, fine, modo });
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
      if (b?.azione === 'chiudi' || b?.azione === 'canone_fuori_stripe' || b?.azione === 'chiudi_abbonamento') {
        const authz = req.headers.get('Authorization') || '';
        if (!(await db.team(authz))) return json({ error: 'NON_AUTORIZZATO' }, 403);
        const p = await db.pagamento({ doc: String(b.doc || '') });
        if (!p) return json({ error: 'NESSUN_PAGAMENTO' }, 404);
        if (b.azione === 'chiudi') return await chiudi(p);
        if (b.azione === 'chiudi_abbonamento') return await chiudiAbbonamento(p, String(b.motivo || '').trim(), emailDi(authz));
        return await canoneFuoriStripe(p, b, emailDi(authz));
      }
      // v4.36: disdetta registrata nel database (rinnovo_disdetta) → chiusura su Stripe
      // v4.42: adeguamento ISTAT registrato nel database (rinnovo_istat) → prezzo dal periodo della decorrenza
      if (b?.azione === 'disdetta' || b?.azione === 'istat') {
        const authz = req.headers.get('Authorization') || '';
        if (!(await db.team(authz))) return json({ error: 'NON_AUTORIZZATO' }, 403);
        const p = await db.pagamento({ doc: String(b.doc || '') });
        return await applicaDisdetta(p, emailDi(authz), b.azione);
      }
      if (b?.azione === 'stato') {
        if (!(await db.team(req.headers.get('Authorization') || ''))) return json({ error: 'NON_AUTORIZZATO' }, 403);
        return json({ configurata: !!KEY, modalita: LIVE ? 'live' : KEY ? 'test' : '', webhook: !!WHS,
          endpoint: (env.get('SUPABASE_URL') || '') + '/functions/v1/lp-pagamenti', rate: true, continuo: true, istat: true, servizi: true, antRate: true, versione: '4.42.0' });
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
    async incassatoSpa(doc) { const r = await sb.from('incassi').select('spa').eq('doc_id', doc).maybeSingle(); if (r.error) throw r.error; return Number(r.data?.spa?.incassato_c || 0); },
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
    async rinnovo(doc) {
      const r = await sb.from('rinnovi').select('*').eq('doc_id', doc).maybeSingle();
      if (r.error) { if (/rinnovi/.test(r.error.message || '')) return null; throw r.error; }   // senza patch 3n
      return r.data;
    },
    async aggiornaRinnovo(doc, patch) {
      const r = await sb.from('rinnovi').update({ ...patch, updated_at: new Date().toISOString() }).eq('doc_id', doc);
      if (r.error) throw r.error;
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
