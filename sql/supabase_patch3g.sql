-- =====================================================================
-- Copia Commissioni · patch 3g · Portale cliente (app v4.28)
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3g_indietro.sql
--
-- Ogni scheda cliente può avere un link personale al portale (decisioni di Edoardo del 14/12/2026):
--   · stesso principio del link del preventivo: chi ha il link entra, senza password né secondo fattore;
--     link lungo e casuale, revocabile e rigenerabile dal tool;
--   · lo creano il team e i partner, questi ultimi solo per le proprie schede;
--   · documenti del cliente = ordini firmati e richieste di pagamento inviate con la sua P.IVA o il suo codice fiscale,
--     venduti da chi possiede la scheda: scheda del team → vendite dirette; scheda di un partner → solo quel partner;
--   · ogni apertura e ogni azione del cliente resta nel registro (portale_eventi), visibile nella scheda;
--   · i contenuti dell'Assistenza (guide, contatti, termini, privacy) li gestiscono gli amministratori.
-- Il cliente non chiama mai il database: passa dalla funzione lp-portale (chiave di servizio).
-- =====================================================================

-- 1) TABELLE ---------------------------------------------------------------------------------------
create table if not exists public.portale_link (
  cliente_id      text primary key references public.clienti(id) on delete cascade,
  token           text not null unique,
  attivo          boolean not null default true,
  partner_id      text,                       -- null: scheda del team (vendite dirette) · altrimenti partner della scheda (solo i suoi documenti)
  creato_at       timestamptz not null default now(),
  creato_da       uuid,
  creato_email    text,
  disattivato_at  timestamptz,
  aperture        integer not null default 0,
  ultimo_accesso  timestamptz,
  constraint portale_link_token_ck check (token ~ '^[0-9a-f]{48}$')
);
create table if not exists public.portale_eventi (
  id          bigint generated always as identity primary key,
  cliente_id  text not null references public.clienti(id) on delete cascade,
  at          timestamptz not null default now(),
  azione      text not null,
  dettaglio   jsonb not null default '{}'::jsonb,
  attore      text not null default 'cliente',  -- 'cliente' oppure l'email di chi ha agito dal tool
  ip          text not null default '',
  ua          text not null default ''
);
create index if not exists portale_eventi_cli_idx on public.portale_eventi(cliente_id, at desc);
create table if not exists public.portale_contenuti (
  id          uuid primary key default gen_random_uuid(),
  sezione     text not null,
  titolo      text not null,
  testo       text not null default '',
  url         text not null default '',
  tipo        text not null default '',
  valore      text not null default '',
  ordine      integer not null default 0,
  attivo      boolean not null default true,
  updated_at  timestamptz not null default now(),
  updated_by  text,
  constraint portale_contenuti_ck check (
        sezione in ('guida', 'contatto', 'legale')
    and length(btrim(titolo)) between 1 and 120
    and length(testo) <= 600
    and (url = '' or url ~ '^https://[^\s]+$')
    and length(url) <= 500
    and length(valore) <= 200
    and (sezione <> 'contatto' or (tipo in ('telefono', 'email') and length(btrim(valore)) > 0))
    and (sezione = 'contatto' or url <> ''))
);
alter table public.portale_link enable row level security;
alter table public.portale_eventi enable row level security;
alter table public.portale_contenuti enable row level security;
-- nessun accesso diretto: solo con le funzioni qui sotto
revoke all on public.portale_link, public.portale_eventi, public.portale_contenuti from anon, authenticated;
grant select, insert, update, delete on public.portale_link, public.portale_eventi, public.portale_contenuti to service_role;

-- contenuti iniziali (solo se la tabella è vuota)
insert into public.portale_contenuti (sezione, titolo, testo, url, tipo, valore, ordine)
select * from (values
  ('guida',    'Fiscalità: Fiskaly, Fisco Online e POS', 'Guida illustrata con screenshot e tutorial passo passo per la parte fiscale.', 'https://lotuspecas-ep.github.io/fiscalita/', '', '', 10),
  ('contatto', 'Assistenza portale, pagamenti e amministrazione', 'Link del portale, rate, ricevute e fatture.', '', 'telefono', '+39 334 752 1694', 10),
  ('contatto', 'Assistenza tecnica', 'Software, cassa, stampanti e installazione.', '', 'telefono', '+39 333 400 9468', 20),
  ('contatto', 'Email', 'Per richieste scritte.', '', 'email', 'info@lotuspecas.it', 30),
  ('legale',   'Termini e condizioni', '', 'https://lotuspecas-ep.github.io/preventivi-listini/termini.html', '', '', 10),
  ('legale',   'Informativa privacy', '', 'https://lotuspecas-ep.github.io/preventivi-listini/privacy.html', '', '', 20)
) v(sezione, titolo, testo, url, tipo, valore, ordine)
where not exists (select 1 from public.portale_contenuti);

-- 2) REGOLE ----------------------------------------------------------------------------------------
-- P.IVA o codice fiscale confrontabili: solo lettere e cifre, maiuscole, senza "IT" davanti alle 11 cifre
create or replace function public.portale_norm_fisc(t text) returns text
language sql immutable set search_path = public as $$
  select nullif(regexp_replace(regexp_replace(upper(coalesce(t, '')), '[^0-9A-Z]', '', 'g'), '^IT(?=[0-9]{11}$)', ''), '')
$$;
-- chi può creare, inviare e revocare il link di una scheda: il team, chi ha creato la scheda e i suoi colleghi
-- (come la modifica della scheda; il Premium vede la rete in sola lettura e non crea link per i sub-partner)
create or replace function public.portale_puo(p_cli text) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and exists (select 1 from public.clienti c where c.id = p_cli
     and (public.is_team() or c.created_by = auth.uid() or public.stesso_partner(c.created_by)))
$$;
-- di chi è la scheda: partner di chi l'ha creata (null = team)
create or replace function public.portale_partner_di(p_cli text) returns text
language sql stable security definer set search_path = public as $$
  select pu.partner_id from public.clienti c join public.partner_utenti pu on pu.user_id = c.created_by where c.id = p_cli limit 1
$$;
-- documenti del portale: ordini firmati e richieste di pagamento inviate con la P.IVA o il codice fiscale della scheda,
-- venduti da chi possiede la scheda: team → documenti del team (non dei partner); partner → solo i documenti dei suoi utenti
create or replace function public.portale_doc_ids(p_cli text, p_partner text) returns setof text
language sql stable security definer set search_path = public as $$
  select d.id from public.documenti d join public.clienti c on c.id = p_cli
   where ((d.tipo = 'ordine' and d.status = 'firmato') or (d.tipo = 'pagamento' and d.status = 'inviato'))
     and ((public.portale_norm_fisc(c.piva) is not null
           and public.portale_norm_fisc(c.piva) in (public.portale_norm_fisc(d.payload -> 'cli' ->> 'piva'), public.portale_norm_fisc(d.payload -> 'cli' ->> 'codFisc')))
       or (public.portale_norm_fisc(c.cod_fisc) is not null
           and public.portale_norm_fisc(c.cod_fisc) in (public.portale_norm_fisc(d.payload -> 'cli' ->> 'codFisc'), public.portale_norm_fisc(d.payload -> 'cli' ->> 'piva'))))
     and (case when p_partner is null
               then not exists (select 1 from public.partner_utenti pu where pu.user_id = d.owner)
               else d.owner in (select pu.user_id from public.partner_utenti pu where pu.partner_id = p_partner and pu.user_id is not null) end)
$$;
-- registro dell'area clienti: si conservano 24 mesi (informativa privacy), i più vecchi si cancellano a ogni nuova voce
create or replace function public._portale_log(p_cli text, p_azione text, p_dett jsonb, p_attore text, p_ip text, p_ua text) returns void
language sql security definer set search_path = public as $$
  insert into public.portale_eventi (cliente_id, azione, dettaglio, attore, ip, ua)
  values (p_cli, p_azione, coalesce(p_dett, '{}'::jsonb), coalesce(nullif(p_attore, ''), 'cliente'), left(coalesce(p_ip, ''), 100), left(coalesce(p_ua, ''), 300));
  delete from public.portale_eventi where cliente_id = p_cli and at < now() - interval '24 months';
$$;

-- 3) DAL TOOL (utenti collegati) ------------------------------------------------------------------
create or replace function public.portale_link_info(p_cli text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare l public.portale_link; c public.clienti; n int;
begin
  if not public.portale_puo(p_cli) then return null; end if;
  select * into c from public.clienti where id = p_cli;
  select * into l from public.portale_link where cliente_id = p_cli;
  select count(*) into n from public.portale_doc_ids(p_cli, public.portale_partner_di(p_cli));
  return jsonb_build_object(
    'esiste', l.cliente_id is not null, 'attivo', coalesce(l.attivo, false), 'token', case when l.attivo then l.token end,
    'creato_at', l.creato_at, 'creato_email', l.creato_email, 'disattivato_at', l.disattivato_at,
    'aperture', coalesce(l.aperture, 0), 'ultimo_accesso', l.ultimo_accesso,
    'ambito', case when public.portale_partner_di(p_cli) is null then 'team' else 'partner' end,
    'fiscale', public.portale_norm_fisc(c.piva) is not null or public.portale_norm_fisc(c.cod_fisc) is not null,
    'documenti', n);
end $$;

-- crea il link (o restituisce quello attivo); p_nuovo = true lo rigenera: il vecchio smette subito di funzionare
create or replace function public.portale_link_crea(p_cli text, p_nuovo boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare l public.portale_link; tok text; em text := coalesce(auth.jwt() ->> 'email', ''); par text := public.portale_partner_di(p_cli);
begin
  if not public.portale_puo(p_cli) then raise exception 'PORTALE: non autorizzato'; end if;
  select * into l from public.portale_link where cliente_id = p_cli for update;
  if found and l.attivo and not coalesce(p_nuovo, false) then return public.portale_link_info(p_cli); end if;
  tok := encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.portale_link (cliente_id, token, attivo, partner_id, creato_at, creato_da, creato_email, disattivato_at)
  values (p_cli, tok, true, par, now(), auth.uid(), em, null)
  on conflict (cliente_id) do update set token = excluded.token, attivo = true, partner_id = excluded.partner_id,
    creato_at = excluded.creato_at, creato_da = excluded.creato_da, creato_email = excluded.creato_email, disattivato_at = null;
  perform public._portale_log(p_cli, case when l.cliente_id is null then 'link_creato' when l.attivo then 'link_rigenerato' else 'link_riattivato' end,
    jsonb_build_object('ambito', case when par is null then 'team' else 'partner' end), em, '', '');
  return public.portale_link_info(p_cli);
end $$;

create or replace function public.portale_link_disattiva(p_cli text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare em text := coalesce(auth.jwt() ->> 'email', '');
begin
  if not public.portale_puo(p_cli) then raise exception 'PORTALE: non autorizzato'; end if;
  update public.portale_link set attivo = false, disattivato_at = now() where cliente_id = p_cli and attivo;
  if found then perform public._portale_log(p_cli, 'link_disattivato', '{}'::jsonb, em, '', ''); end if;
  return public.portale_link_info(p_cli);
end $$;

-- invio del link dal tool (WhatsApp, email, copia): resta nello storico
create or replace function public.portale_link_inviato(p_cli text, p_canale text, p_a text default '') returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.portale_puo(p_cli) then raise exception 'PORTALE: non autorizzato'; end if;
  if coalesce(p_canale, '') not in ('whatsapp', 'email', 'copia') then raise exception 'PORTALE: canale non valido'; end if;
  if not exists (select 1 from public.portale_link where cliente_id = p_cli and attivo) then raise exception 'PORTALE: nessun link attivo'; end if;
  perform public._portale_log(p_cli, 'link_inviato', jsonb_build_object('canale', p_canale, 'a', left(coalesce(p_a, ''), 200)),
    coalesce(auth.jwt() ->> 'email', ''), '', '');
end $$;

create or replace function public.portale_storico(p_cli text, p_max int default 100) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.portale_puo(p_cli) then null else coalesce((
    select jsonb_agg(jsonb_build_object('at', e.at, 'azione', e.azione, 'dettaglio', e.dettaglio, 'attore', e.attore, 'ua', e.ua) order by e.at desc, e.id desc)
      from (select * from public.portale_eventi where cliente_id = p_cli order by at desc, id desc limit greatest(1, least(coalesce(p_max, 100), 500))) e), '[]'::jsonb) end
$$;

-- link attivi delle schede che l'utente gestisce: il tool li aggiunge ad avvisi, solleciti e ricevute
create or replace function public.portale_link_attivi() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('cliente_id', l.cliente_id, 'token', l.token)), '[]'::jsonb)
    from public.portale_link l where l.attivo and public.portale_puo(l.cliente_id)
$$;

-- contenuti dell'Assistenza: lettura per il team, modifica per gli amministratori
create or replace function public.portale_contenuti_lista() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_team() then null else coalesce((select jsonb_agg(to_jsonb(x) order by x.sezione, x.ordine, x.titolo)
    from public.portale_contenuti x), '[]'::jsonb) end
$$;
create or replace function public.portale_contenuto_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.portale_contenuti; vid uuid := nullif(p ->> 'id', '')::uuid; em text := coalesce(auth.jwt() ->> 'email', '');
begin
  if not public.is_admin() then raise exception 'PORTALE: solo gli amministratori modificano l''Assistenza'; end if;
  if vid is null then
    insert into public.portale_contenuti (sezione, titolo, testo, url, tipo, valore, ordine, attivo, updated_by)
    values (p ->> 'sezione', btrim(coalesce(p ->> 'titolo', '')), btrim(coalesce(p ->> 'testo', '')), btrim(coalesce(p ->> 'url', '')),
            coalesce(p ->> 'tipo', ''), btrim(coalesce(p ->> 'valore', '')), coalesce((p ->> 'ordine')::int, 0), coalesce((p ->> 'attivo')::boolean, true), em)
    returning * into r;
  else
    update public.portale_contenuti set sezione = p ->> 'sezione', titolo = btrim(coalesce(p ->> 'titolo', '')), testo = btrim(coalesce(p ->> 'testo', '')),
      url = btrim(coalesce(p ->> 'url', '')), tipo = coalesce(p ->> 'tipo', ''), valore = btrim(coalesce(p ->> 'valore', '')),
      ordine = coalesce((p ->> 'ordine')::int, 0), attivo = coalesce((p ->> 'attivo')::boolean, true), updated_at = now(), updated_by = em
     where id = vid returning * into r;
    if not found then raise exception 'PORTALE: contenuto non trovato'; end if;
  end if;
  return to_jsonb(r);
end $$;
create or replace function public.portale_contenuto_elimina(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'PORTALE: solo gli amministratori modificano l''Assistenza'; end if;
  delete from public.portale_contenuti where id = p_id;
end $$;

-- 4) DAL CLIENTE (solo la funzione lp-portale, con la chiave di servizio) -------------------------
-- dati del portale: scheda (essenziale), documenti, pagamenti, rate con link, incassi, fatture (senza PDF), Assistenza
create or replace function public.portale_apri(p_token text, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare l public.portale_link; c public.clienti; ids text[]; ultimo timestamptz;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into l from public.portale_link where token = p_token;
  if not found or not l.attivo then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into c from public.clienti where id = l.cliente_id;
  if not found or c.active is false then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  -- l'ambito segue la scheda anche se nel frattempo è cambiata (link creato prima)
  select coalesce(array_agg(x), '{}') into ids from public.portale_doc_ids(l.cliente_id, public.portale_partner_di(l.cliente_id)) x;
  -- un'apertura ogni 10 minuti per dispositivo nel registro (i ricaricamenti non contano)
  select max(at) into ultimo from public.portale_eventi
   where cliente_id = l.cliente_id and azione = 'aperto' and ua = left(coalesce(p_ua, ''), 300) and at > now() - interval '10 minutes';
  if ultimo is null then
    update public.portale_link set aperture = aperture + 1, ultimo_accesso = now() where cliente_id = l.cliente_id;
    perform public._portale_log(l.cliente_id, 'aperto', jsonb_build_object('documenti', coalesce(array_length(ids, 1), 0)), 'cliente', p_ip, p_ua);
  else
    update public.portale_link set ultimo_accesso = now() where cliente_id = l.cliente_id;
  end if;
  return jsonb_build_object(
    'cliente', jsonb_build_object('ragione', c.ragione, 'piva', c.piva, 'cod_fisc', c.cod_fisc, 'citta', c.citta, 'prov', c.prov),
    'partner', l.partner_id is not null,
    'documenti', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'tipo', d.tipo, 'status', d.status, 'numero', d.numero, 'data', d.data,
        'cliente', d.cliente, 'importo', d.importo, 'pay_mode', d.pay_mode, 'plan', d.plan, 'signed', d.signed, 'hash', d.hash, 'hash_ver', d.hash_ver,
        'created_at', d.created_at, 'updated_at', d.updated_at, 'payload', d.payload) order by d.data desc nulls last, d.numero desc)
        from public.documenti d where d.id = any(ids)), '[]'::jsonb),
    'pagamenti', coalesce((select jsonb_agg(to_jsonb(p) - array['sessione', 'sessione_url', 'sessione_scade', 'stripe_customer', 'stripe_pi', 'stripe_sub', 'creato_da'])
        from public.pagamenti p where p.doc_id = any(ids)), '[]'::jsonb),
    'quote', coalesce((select jsonb_agg(to_jsonb(q) - array['sessione', 'sessione_url', 'sessione_scade', 'stripe_customer', 'stripe_pi', 'creato_da'])
        from public.pagamenti_quote q where q.doc_id = any(ids)), '[]'::jsonb),
    'incassi', coalesce((select jsonb_agg(jsonb_build_object('doc_id', i.doc_id, 'scadenza', i.scadenza, 'stato', i.stato,
        'incassato_c', i.incassato_c, 'incassato_il', i.incassato_il, 'estremi', i.estremi))
        from public.incassi i where i.doc_id = any(ids)), '[]'::jsonb),
    'fatture', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'doc_id', f.doc_id, 'numero', f.numero, 'data', f.data, 'scadenza', f.scadenza,
        'importo_c', f.importo_c, 'stato', f.stato, 'fonte', f.fonte) order by f.data desc nulls last)
        from public.fatture f where f.doc_id = any(ids) and f.stato <> 'annullata'), '[]'::jsonb),
    'assistenza', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'sezione', x.sezione, 'titolo', x.titolo, 'testo', x.testo, 'url', x.url,
        'tipo', x.tipo, 'valore', x.valore) order by x.sezione, x.ordine, x.titolo)
        from public.portale_contenuti x where x.attivo), '[]'::jsonb));
end $$;

-- azioni del cliente nel portale, per lo storico della scheda
create or replace function public.portale_evento(p_token text, p_azione text, p_dett jsonb default '{}'::jsonb, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare l public.portale_link; d jsonb := '{}'::jsonb; k text;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into l from public.portale_link where token = p_token and attivo;
  if not found then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  if coalesce(p_azione, '') not in ('paga', 'ricevuta', 'documento', 'guida', 'contatto', 'legale', 'sezione') then
    return jsonb_build_object('error', 'AZIONE');
  end if;
  -- solo campi noti e brevi
  foreach k in array array['doc', 'numero', 'voce', 'quota', 'importo', 'titolo', 'url', 'tipo', 'sezione'] loop
    if p_dett ? k then d := d || jsonb_build_object(k, left(p_dett ->> k, 200)); end if;
  end loop;
  if d ? 'doc' and not (d ->> 'doc' in (select public.portale_doc_ids(l.cliente_id, public.portale_partner_di(l.cliente_id)))) then
    return jsonb_build_object('error', 'DOCUMENTO');
  end if;
  perform public._portale_log(l.cliente_id, p_azione, d, 'cliente', p_ip, p_ua);
  return jsonb_build_object('ok', true);
end $$;

-- copia firmata (PDF caricato nel tool) di un documento del portale: percorso nel deposito "firmati"
create or replace function public.portale_copia(p_token text, p_doc text, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare l public.portale_link; d public.documenti; sc jsonb;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into l from public.portale_link where token = p_token and attivo;
  if not found then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  if not (coalesce(p_doc, '') in (select public.portale_doc_ids(l.cliente_id, public.portale_partner_di(l.cliente_id)))) then return jsonb_build_object('error', 'DOCUMENTO'); end if;
  select * into d from public.documenti where id = p_doc;
  sc := d.payload -> 'meta' -> 'signedCopy';
  if sc is null or coalesce(sc ->> 'path', '') = '' or split_part(sc ->> 'path', '/', 1) <> d.id then return jsonb_build_object('error', 'NESSUNA_COPIA'); end if;
  perform public._portale_log(l.cliente_id, 'copia_firmata', jsonb_build_object('doc', d.id, 'numero', d.numero), 'cliente', p_ip, p_ua);
  return jsonb_build_object('path', sc ->> 'path', 'nome', coalesce(d.numero, 'documento') || '_firmato.pdf');
end $$;

-- 5) PERMESSI --------------------------------------------------------------------------------------
revoke all on function public.portale_norm_fisc(text), public.portale_puo(text), public.portale_partner_di(text), public.portale_doc_ids(text, text),
  public._portale_log(text, text, jsonb, text, text, text), public.portale_link_info(text), public.portale_link_crea(text, boolean),
  public.portale_link_disattiva(text), public.portale_link_inviato(text, text, text), public.portale_storico(text, int), public.portale_link_attivi(),
  public.portale_contenuti_lista(), public.portale_contenuto_salva(jsonb), public.portale_contenuto_elimina(uuid),
  public.portale_apri(text, text, text), public.portale_evento(text, text, jsonb, text, text), public.portale_copia(text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.portale_link_info(text), public.portale_link_crea(text, boolean), public.portale_link_disattiva(text),
  public.portale_link_inviato(text, text, text), public.portale_storico(text, int), public.portale_link_attivi(), public.portale_contenuti_lista(),
  public.portale_contenuto_salva(jsonb), public.portale_contenuto_elimina(uuid) to authenticated;
grant execute on function public.portale_norm_fisc(text), public.portale_puo(text), public.portale_partner_di(text), public.portale_doc_ids(text, text),
  public._portale_log(text, text, jsonb, text, text, text), public.portale_link_info(text), public.portale_link_crea(text, boolean),
  public.portale_link_disattiva(text), public.portale_link_inviato(text, text, text), public.portale_storico(text, int), public.portale_link_attivi(),
  public.portale_contenuti_lista(), public.portale_contenuto_salva(jsonb), public.portale_contenuto_elimina(uuid),
  public.portale_apri(text, text, text), public.portale_evento(text, text, jsonb, text, text), public.portale_copia(text, text, text, text)
  to service_role;

select 'patch 3g applicata: portale cliente (tabelle portale_link, portale_eventi, portale_contenuti e funzioni portale_*)' as esito;
