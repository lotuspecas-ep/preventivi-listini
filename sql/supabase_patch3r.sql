-- =====================================================================
-- Copia Commissioni · patch 3r · Ordini da firmare nel Portale cliente (app v4.40.2) · 17/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3r_indietro.sql
--
-- Perché (decisioni del 17/12/2026):
--   - All'emissione di un ordine il link con PIN per la firma nasce da solo. Il cliente lo trova anche nel suo
--     Portale cliente («Da firmare» → «Apri e firma»): è lo stesso link dell'email.
--   - Per aprire e firmare serve sempre il PIN mandato a parte: il link del portale non ha un secondo fattore.
--
-- Cosa cambia:
--   1) portale_doc_ids_firma: ordini emessi e non ancora firmati del cliente, con le stesse regole di portale_doc_ids
--      (P.IVA o codice fiscale, vendite del team oppure del partner della scheda).
--   2) portale_apri: in più «da_firmare» = numero, data, scadenza e link degli ordini con un link attivo.
--      Niente importi né PIN. Link bloccato per troppi PIN errati: nessun link. Il resto della risposta è identico alla 3p.
--   3) lp_db_versione: 3r.
--   Copia delle funzioni sostituite in backup.funzioni_20261217_3r.
-- Niente cambia per documenti, impronte, link, PIN, pagamenti e per lp-portale (passa la risposta così com'è).
-- Si ferma se manca la patch 3q: niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
begin
  if to_regprocedure('public.lp_db_versione()') is null or coalesce(public.lp_db_versione() ->> 'patch', '') < '3q' then
    raise exception 'Patch 3r: serve la patch 3q. Niente modificato.'; end if;
  if to_regprocedure('public.portale_apri(text, text, text)') is null or to_regprocedure('public.portale_doc_ids(text, text)') is null
     or to_regclass('public.doc_shares') is null then
    raise exception 'Patch 3r: portale (3g) o link con PIN (doc_shares) assenti. Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261217_3r (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261217_3r enable row level security;
insert into backup.funzioni_20261217_3r (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid in ('public.portale_apri(text, text, text)'::regprocedure, 'public.lp_db_versione()'::regprocedure)
on conflict (nome) do nothing;

-- 1) ordini da firmare del cliente --------------------------------------------------------------------------
create or replace function public.portale_doc_ids_firma(p_cli text, p_partner text) returns setof text
language sql stable security definer set search_path = public as $$
  /* (3r) ordini emessi e non ancora firmati: stesse regole di portale_doc_ids (P.IVA o codice fiscale, vendite del team o del partner) */
  select d.id from public.documenti d join public.clienti c on c.id = p_cli
   where d.tipo = 'ordine' and d.status = 'emesso'
     and ((public.portale_norm_fisc(c.piva) is not null
           and public.portale_norm_fisc(c.piva) in (public.portale_norm_fisc(d.payload -> 'cli' ->> 'piva'), public.portale_norm_fisc(d.payload -> 'cli' ->> 'codFisc')))
       or (public.portale_norm_fisc(c.cod_fisc) is not null
           and public.portale_norm_fisc(c.cod_fisc) in (public.portale_norm_fisc(d.payload -> 'cli' ->> 'codFisc'), public.portale_norm_fisc(d.payload -> 'cli' ->> 'piva'))))
     and (case when p_partner is null
               then not exists (select 1 from public.partner_utenti pu where pu.user_id = d.owner)
               else d.owner in (select pu.user_id from public.partner_utenti pu where pu.partner_id = p_partner and pu.user_id is not null) end)
$$;

-- 2) portale: in più gli ordini da firmare ------------------------------------------------------------------
create or replace function public.portale_apri(p_token text, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
-- v4.36 (3n): anche le disdette dei contratti senza scadenza (solo data di fine)
-- v4.38 (3p): canoni adeguati (ISTAT) e assistenza sospesa per un canone non pagato
-- v4.40.2 (3r): ordini da firmare con il link attivo (per aprirli serve sempre il PIN mandato a parte)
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
        'incassato_c', i.incassato_c, 'incassato_il', i.incassato_il, 'estremi', i.estremi))
        from public.incassi i where i.doc_id = any(ids)), '[]'::jsonb),
    'fatture', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'doc_id', f.doc_id, 'numero', f.numero, 'data', f.data, 'scadenza', f.scadenza,
        'importo_c', f.importo_c, 'stato', f.stato, 'fonte', f.fonte) order by f.data desc nulls last)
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

-- 3) versione ---------------------------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3r) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3r')
$$;

-- 4) permessi: le funzioni del portale le usa solo lp-portale (service_role) ----------------------------------
revoke all on function public.portale_doc_ids_firma(text, text), public.portale_apri(text, text, text) from public, anon, authenticated;
grant execute on function public.portale_doc_ids_firma(text, text), public.portale_apri(text, text, text) to service_role;
revoke all on function public.lp_db_versione() from public, anon;
grant execute on function public.lp_db_versione() to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  (select (public.lp_db_versione() ->> 'patch')) = '3r'                                                       as versione,
  pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) like '%(3r)%'                     as portale_3r,
  to_regprocedure('public.portale_doc_ids_firma(text, text)') is not null                                     as ordini_da_firmare,
  not has_function_privilege('anon', 'public.portale_doc_ids_firma(text, text)', 'execute')                   as chiusa_anon,
  not has_function_privilege('authenticated', 'public.portale_apri(text, text, text)', 'execute')             as portale_chiuso_utenti,
  has_function_privilege('service_role', 'public.portale_apri(text, text, text)', 'execute')                  as portale_per_lp_portale,
  (select count(*) from backup.funzioni_20261217_3r) = 2                                                      as copia_2_funzioni;
