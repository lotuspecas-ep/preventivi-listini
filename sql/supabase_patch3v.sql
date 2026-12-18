-- =====================================================================
-- Copia Commissioni · patch 3v · Incassi dei Servizi pagati a parte (app v4.41.1) · 18/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3v_indietro.sql
--
-- Perché (decisioni del 18/12/2026): i servizi pagati a parte di un ordine (payload.spa, v4.41) hanno scadenze proprie
-- e una fattura separata, ma restano una sola voce per cliente in Incassi, Anagrafica clienti e Portale cliente.
-- incassi.doc_id è chiave primaria (una riga per documento): gli incassi dei servizi stanno nella stessa riga,
-- in una colonna propria, così nessuna funzione esistente cambia comportamento.
--
-- Cosa cambia:
--   1) incassi.spa (jsonb, nulla finché non si registra un pagamento dei servizi):
--      {stato, incassato_c, incassato_il, estremi[]}. Stessi stati di incassi.stato.
--   2) fatture.parte: 'ordine' (tutte le fatture di oggi) o 'servizi'. Il resto della tabella non cambia.
--   3) pagamento_registra_spa(...): pagamento dei servizi ricevuto (bonifico, SDD, Ri.Ba., ...). Stesse regole
--      di pagamento_registra: chi vede il documento, ordine firmato, importo entro il residuo dei servizi.
--   4) pagamento_spa_riapri(doc): servizi di nuovo da incassare (insoluto), gli estremi restano come storico.
--   5) portale_apri: in più incassi.spa e fatture.parte. Il resto è identico alla 3r.
--   6) lp_db_versione: 3v. Copia di portale_apri e lp_db_versione in backup.funzioni_20261218_3v.
-- Niente cambia per documenti, impronte, firme, pagamenti dell'ordine, Stripe e link del portale.
-- Si ferma se manca la 3u o se portale_apri non è quella della 3r (o già la 3v): niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
declare src text;
begin
  if to_regprocedure('public.lp_db_versione()') is null or coalesce(public.lp_db_versione() ->> 'patch', '') < '3u' then
    raise exception 'Patch 3v: serve la patch 3u. Niente modificato.'; end if;
  if to_regclass('public.incassi') is null or to_regclass('public.fatture') is null
     or to_regprocedure('public._doc_event(text, text, text, text, text, jsonb)') is null
     or to_regprocedure('public.is_member(text)') is null or to_regprocedure('public.portale_apri(text, text, text)') is null then
    raise exception 'Patch 3v: mancano incassi, fatture, _doc_event, is_member o portale_apri. Niente modificato.'; end if;
  select p.prosrc into src from pg_proc p where p.oid = 'public.portale_apri(text, text, text)'::regprocedure;
  if position('v4.40.2 (3r)' in src) = 0 or (position('v4.41.1 (3v)' in src) = 0 and position('''spa''' in src) > 0) then
    raise exception 'Patch 3v: portale_apri non è quella attesa (3r). Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261218_3v (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261218_3v enable row level security;
insert into backup.funzioni_20261218_3v (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid in ('public.lp_db_versione()'::regprocedure, 'public.portale_apri(text, text, text)'::regprocedure)
   and position('(3v)' in p.prosrc) = 0
on conflict (nome) do nothing;

-- 1) incassi dei servizi ------------------------------------------------------------------------------------
alter table public.incassi add column if not exists spa jsonb;
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'incassi_spa_ck') then
    alter table public.incassi add constraint incassi_spa_ck check (
      spa is null or (
        jsonb_typeof(spa) = 'object'
        and octet_length(spa::text) <= 60000
        and coalesce(spa ->> 'stato', 'da_incassare') in ('da_incassare', 'parziale', 'incassato', 'insoluto')
        and (spa -> 'incassato_c' is null or jsonb_typeof(spa -> 'incassato_c') = 'number')
        and (spa -> 'estremi' is null or jsonb_typeof(spa -> 'estremi') = 'array')
      ));
  end if;
end $ck$;

-- 2) fattura dell'ordine o dei servizi ------------------------------------------------------------------------
alter table public.fatture add column if not exists parte text not null default 'ordine';
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'fatture_parte_ck') then
    alter table public.fatture add constraint fatture_parte_ck check (parte in ('ordine', 'servizi'));
  end if;
end $ck$;

-- 3) pagamento dei servizi ricevuto -------------------------------------------------------------------------
create or replace function public.pagamento_registra_spa(p_doc text, p_data date, p_importo_c bigint, p_metodo text,
                                                         p_riferimento text, p_note text, p_totale_c bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
-- v4.41.1 (3v): servizi pagati a parte, nella colonna incassi.spa; stesse regole di pagamento_registra
declare d public.documenti; y public.incassi; s jsonb; voce jsonb; inc bigint; nuovo bigint; st text;
        chi text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = auth.uid() or public.is_team() or public.is_member(d.id)) then
    raise exception 'documento non accessibile'; end if;
  if d.status <> 'firmato' then raise exception 'documento non firmato'; end if;
  if jsonb_typeof(d.payload -> 'spa' -> 'righe') is distinct from 'array' or jsonb_array_length(d.payload -> 'spa' -> 'righe') = 0 then
    raise exception 'il documento non ha servizi pagati a parte'; end if;
  if p_metodo not in ('bonifico', 'riba', 'sdd', 'assegno', 'contanti', 'escrow', 'pos', 'altro') then
    raise exception 'metodo non valido'; end if;
  if p_importo_c is null or p_importo_c <= 0 then raise exception 'importo non valido'; end if;
  if p_totale_c is null or p_totale_c <= 0 then raise exception 'totale non valido'; end if;
  if p_data is null or p_data > current_date + 1 or p_data < current_date - 3650 then raise exception 'data non valida'; end if;
  if length(coalesce(p_riferimento, '')) > 80 then raise exception 'riferimento troppo lungo (max 80)'; end if;
  if length(coalesce(p_note, '')) > 300 then raise exception 'nota troppo lunga (max 300)'; end if;

  select * into y from public.incassi where doc_id = p_doc for update;
  s := case when jsonb_typeof(y.spa) = 'object' then y.spa else '{}'::jsonb end;
  inc := coalesce((s ->> 'incassato_c')::bigint, 0);
  if inc >= p_totale_c then raise exception 'servizi già saldati'; end if;

  voce := jsonb_build_object('at', now(), 'data', p_data, 'importo_c', p_importo_c, 'metodo', p_metodo,
            'riferimento', nullif(trim(coalesce(p_riferimento, '')), ''), 'note', nullif(trim(coalesce(p_note, '')), ''), 'da', chi);
  nuovo := least(inc + p_importo_c, p_totale_c);
  st := case when nuovo >= p_totale_c then 'incassato' else 'parziale' end;
  s := s || jsonb_build_object('stato', st, 'incassato_c', nuovo,
         'incassato_il', greatest(coalesce((s ->> 'incassato_il')::date, p_data), p_data),
         'estremi', jsonb_path_query_array(jsonb_build_array(voce) || coalesce(s -> 'estremi', '[]'::jsonb), '$[0 to 199]'));
  insert into public.incassi (doc_id, spa) values (p_doc, s)
  on conflict (doc_id) do update set spa = excluded.spa
  returning * into y;
  perform public._doc_event(p_doc, 'pagamento_registrato', p_metodo, '', chi, (voce - 'at' - 'da') || jsonb_build_object('parte', 'servizi'));
  return jsonb_build_object('incasso', to_jsonb(y));
end $$;

-- 4) servizi di nuovo da incassare (insoluto): gli estremi restano come storico ------------------------------
create or replace function public.pagamento_spa_riapri(p_doc text)
returns jsonb language plpgsql security definer set search_path = public as $$
-- v4.41.1 (3v)
declare d public.documenti; y public.incassi; s jsonb; prima text; chi text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = auth.uid() or public.is_team() or public.is_member(d.id)) then
    raise exception 'documento non accessibile'; end if;
  select * into y from public.incassi where doc_id = p_doc for update;
  if not found or jsonb_typeof(y.spa) is distinct from 'object' then raise exception 'nessun pagamento dei servizi registrato'; end if;
  prima := coalesce(y.spa ->> 'stato', 'da_incassare');
  s := y.spa || jsonb_build_object('stato', 'da_incassare', 'incassato_c', 0, 'incassato_il', null, 'riaperto', jsonb_build_object('at', now(), 'da', chi));
  update public.incassi set spa = s where doc_id = p_doc returning * into y;
  perform public._doc_event(p_doc, 'incasso_stato', '', '', chi, jsonb_build_object('parte', 'servizi', 'da', prima, 'a', 'da_incassare'));
  return jsonb_build_object('incasso', to_jsonb(y));
end $$;

-- 5) portale: in più gli incassi dei servizi e la parte della fattura -----------------------------------------
create or replace function public.portale_apri(p_token text, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
-- v4.36 (3n): anche le disdette dei contratti senza scadenza (solo data di fine)
-- v4.38 (3p): canoni adeguati (ISTAT) e assistenza sospesa per un canone non pagato
-- v4.40.2 (3r): ordini da firmare con il link attivo (per aprirli serve sempre il PIN mandato a parte)
-- v4.41.1 (3v): incassi dei servizi pagati a parte (spa) e parte della fattura (ordine o servizi)
declare l public.portale_link; c public.clienti; ids text[]; firma text[]; ultimo timestamptz;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into l from public.portale_link where token = p_token;
  if not found or not l.attivo then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into c from public.clienti where id = l.cliente_id;
  if not found or c.active is false then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  -- l'ambito segue la scheda anche se nel frattempo è cambiata (link creato prima)
  select coalesce(array_agg(x), '{}') into ids from public.portale_doc_ids(l.cliente_id, public.portale_partner_di(l.cliente_id)) x;
  select coalesce(array_agg(x), '{}') into firma from public.portale_doc_ids_firma(l.cliente_id, public.portale_partner_di(l.cliente_id)) x;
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
        'incassato_c', i.incassato_c, 'incassato_il', i.incassato_il, 'estremi', i.estremi, 'spa', i.spa))
        from public.incassi i where i.doc_id = any(ids)), '[]'::jsonb),
    'fatture', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'doc_id', f.doc_id, 'numero', f.numero, 'data', f.data, 'scadenza', f.scadenza,
        'importo_c', f.importo_c, 'stato', f.stato, 'fonte', f.fonte, 'parte', f.parte) order by f.data desc nulls last)
        from public.fatture f where f.doc_id = any(ids) and f.stato <> 'annullata'), '[]'::jsonb),
    'assistenza', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'sezione', x.sezione, 'titolo', x.titolo, 'testo', x.testo, 'url', x.url,
        'tipo', x.tipo, 'valore', x.valore) order by x.sezione, x.ordine, x.titolo)
        from public.portale_contenuti x where x.attivo), '[]'::jsonb),
    -- v4.31: coperture di assistenza registrate a mano nella scheda. Al cliente vanno solo pacchetto e date:
    -- niente note interne né chi le ha registrate.
    'coperture', coalesce((select jsonb_agg(jsonb_build_object('pacchetto', a ->> 'pacchetto', 'dal', a ->> 'dal', 'al', a ->> 'al'))
        from jsonb_array_elements(case when jsonb_typeof(c.assistenza) = 'array' then c.assistenza else '[]'::jsonb end) a
        where jsonb_typeof(a) = 'object' and coalesce(a ->> 'al', '') ~ '^\d{4}-\d{2}-\d{2}$'), '[]'::jsonb),
    -- v4.36: contratti senza scadenza disdetti: al cliente solo la data di fine (niente note né autore)
    -- v4.38: canoni adeguati (decorrenza e importo) e sospensione in corso (data e canone non pagato)
    'rinnovi', coalesce((select jsonb_agg(jsonb_build_object('doc_id', r.doc_id, 'fine', r.fine,
          'canoni', coalesce((select jsonb_agg(jsonb_build_object('dal', e ->> 'dal', 'importo_c', (e ->> 'importo_c')::bigint, 'perc', (e ->> 'perc')::numeric) order by e ->> 'dal')
                              from jsonb_array_elements(coalesce(r.canoni, '[]'::jsonb)) e), '[]'::jsonb),
          'sospensione', case when r.sospensione ->> 'stato' = 'attiva' then jsonb_build_object('stato', 'attiva', 'dal', r.sospensione ->> 'dal', 'quota', r.sospensione ->> 'quota') end))
        from public.rinnovi r where r.doc_id = any(ids)
         and (r.fine is not null or jsonb_array_length(coalesce(r.canoni, '[]'::jsonb)) > 0 or r.sospensione ->> 'stato' = 'attiva')), '[]'::jsonb),
    -- v4.40.2 (3r): ordini da firmare. Solo numero, data, scadenza e link (lo stesso dell'email): niente importi né PIN.
    -- Link bloccato per troppi PIN errati: nessun link, il cliente ne chiede uno nuovo.
    'da_firmare', coalesce((select jsonb_agg(jsonb_build_object('numero', d.numero, 'data', d.data, 'scade', s.expires,
          'bloccato', s.attempts >= 5, 'token', case when s.attempts < 5 then s.token end) order by d.data desc nulls last, d.numero desc)
        from public.documenti d join public.doc_shares s on s.doc_id = d.id
        where d.id = any(firma) and s.expires > now()), '[]'::jsonb));
end $$;

-- 6) versione ---------------------------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3v) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3v')
$$;

-- 7) permessi -----------------------------------------------------------------------------------------------
revoke all on function public.pagamento_registra_spa(text, date, bigint, text, text, text, bigint), public.pagamento_spa_riapri(text) from public, anon;
grant execute on function public.pagamento_registra_spa(text, date, bigint, text, text, text, bigint), public.pagamento_spa_riapri(text) to authenticated;
revoke all on function public.portale_apri(text, text, text) from public, anon, authenticated;
grant execute on function public.portale_apri(text, text, text) to service_role;
revoke all on function public.lp_db_versione() from public, anon;
grant execute on function public.lp_db_versione() to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  (select (public.lp_db_versione() ->> 'patch')) = '3v'                                                                    as versione,
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'incassi' and column_name = 'spa') as colonna_spa,
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'fatture' and column_name = 'parte') as colonna_parte,
  has_function_privilege('authenticated', 'public.pagamento_registra_spa(text, date, bigint, text, text, text, bigint)', 'execute')
    and not has_function_privilege('anon', 'public.pagamento_registra_spa(text, date, bigint, text, text, text, bigint)', 'execute') as registra_servizi,
  has_function_privilege('authenticated', 'public.pagamento_spa_riapri(text)', 'execute')                                 as riapri_servizi,
  pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) like '%(3v)%'                                   as portale_3v,
  not has_function_privilege('authenticated', 'public.portale_apri(text, text, text)', 'execute')                         as portale_chiuso_utenti,
  (select count(*) from backup.funzioni_20261218_3v) = 2                                                                   as copia_2_funzioni;
