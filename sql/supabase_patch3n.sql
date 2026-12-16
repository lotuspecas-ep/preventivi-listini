-- =====================================================================
-- Copia Commissioni · patch 3n · Abbonamento senza scadenza: disdette e rinnovi (app v4.36) · 16/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3n_indietro.sql
--
-- Perché (richiesta di Edoardo del 16/12/2026): righe «senza scadenza» nei preventivi e negli ordini, con vincolo minimo
-- e poi rinnovo tacito di periodo in periodo fino alla disdetta del cliente. Il documento firmato è sigillato (impronta):
-- dopo il vincolo i rinnovi non stanno nel documento. L'app li calcola dalle date del piano; qui si registra solo ciò che
-- non si può calcolare: la disdetta (quando è arrivata, chi l'ha registrata, data di fine) e, dalla v4.37, le variazioni
-- del canone (ISTAT) e la sospensione dell'assistenza dopo un insoluto.
--
-- Cosa aggiunge:
--   1) tabella public.rinnovi (una riga per contratto senza scadenza, solo quando serve). Lettura: chi vede il documento
--      (stessa regola di incassi); scrittura solo con le funzioni qui sotto o con la chiave di servizio (lp-pagamenti).
--      Chiusa ai tecnici (policy restrittiva no_tecnico, come le tabelle di vendita della patch 3m).
--   2) rinnovo_disdetta(doc, data della disdetta, data di fine, nota): la registrano gli amministratori o l'autore del
--      documento (decisione del 16/12). Controlli: documento firmato con righe senza scadenza, data non futura, fine
--      non prima della fine del vincolo né del preavviso. La fine la calcola l'app (stessa regola di lp-pagamenti).
--      Una disdetta già registrata la cambia solo un amministratore.
--   3) rinnovo_disdetta_annulla(doc, motivo): solo amministratori (disdetta ritirata o registrata per errore).
--   4) portale_apri: restituisce anche le disdette dei documenti del cliente (data di fine), per «fino a disdetta».
--   5) clienti_tecnico (scheda del tecnico, patch 3m): oltre alle coperture registrate a mano, anche quelle dei contratti
--      firmati (decisione di Edoardo del 16/12), calcolate come nell'app: righe Update & Supporto, dalla firma per i mesi
--      della riga; senza scadenza fino alla disdetta. Al tecnico vanno solo pacchetto e date (niente prezzi né documenti).
--   Copia delle due funzioni in uso in backup.funzioni_20261216_3n.
-- Niente cambia per i documenti già emessi: senza righe senza scadenza la tabella resta vuota.
-- Si ferma se portale_apri in uso non è quella della patch 3j o se manca la patch 3m: niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti ----------------------------------------------------------------------------------
do $chk$
declare f text;
begin
  if to_regprocedure('public.is_tecnico()') is null then raise exception 'Patch 3n: serve la patch 3m (is_tecnico). Niente modificato.'; end if;
  if to_regprocedure('public.is_admin()') is null or to_regprocedure('public.is_team()') is null then raise exception 'Patch 3n: is_admin / is_team assenti. Niente modificato.'; end if;
  if to_regprocedure('public._doc_event(text, text, text, text, text, jsonb)') is null then raise exception 'Patch 3n: _doc_event assente. Niente modificato.'; end if;
  if to_regprocedure('public.portale_apri(text, text, text)') is null then raise exception 'Patch 3n: portale_apri assente (patch 3g). Niente modificato.'; end if;
  select pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) into f;
  if f not like '%v4.31: coperture di assistenza registrate a mano%' then raise exception 'Patch 3n: portale_apri in uso non è quella della patch 3j. Niente modificato.'; end if;
  if to_regprocedure('public.clienti_tecnico()') is null then raise exception 'Patch 3n: clienti_tecnico assente (patch 3m). Niente modificato.'; end if;
  select pg_get_functiondef('public.clienti_tecnico()'::regprocedure) into f;
  if f not like '%_team_solo%' or f not like '%''assistenza'', c.assistenza%' then raise exception 'Patch 3n: clienti_tecnico in uso non è quella della patch 3m. Niente modificato.'; end if;
end
$chk$;

-- copia della versione in uso (solo la prima volta: rieseguendo resta la copia originale)
create schema if not exists backup;
create table if not exists backup.funzioni_20261216_3n as
  select p.proname, pg_get_functiondef(p.oid) as def, now() as at
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname in ('portale_apri', 'clienti_tecnico');
alter table backup.funzioni_20261216_3n enable row level security;

-- 1) tabella ----------------------------------------------------------------------------------------
create table if not exists public.rinnovi (
  doc_id        text primary key references public.documenti(id) on delete cascade,
  disdetta_il   date,                                  -- giorno in cui è arrivata la disdetta (PEC o raccomandata)
  fine          date,                                  -- primo giorno non più coperto (l'ultimo è il giorno prima)
  nota          text,
  registrata_da text,
  registrata_at timestamptz,
  stripe        jsonb,                                 -- esito su Stripe (lp-pagamenti, azione «disdetta»)
  canoni        jsonb not null default '[]'::jsonb,    -- v4.37: variazioni del canone (ISTAT) [{dal, importo_c, motivo, da, at}]
  sospensione   jsonb,                                 -- v4.37: sospensione dell'assistenza dopo un insoluto (autore + amministratore)
  eventi        jsonb not null default '[]'::jsonb,
  updated_at    timestamptz not null default now()
);
alter table public.rinnovi enable row level security;
-- lettura: chi vede il documento (la sottoquery applica le policy di documenti)
drop policy if exists rinnovi_sel on public.rinnovi;
create policy rinnovi_sel on public.rinnovi for select to authenticated
  using (exists (select 1 from public.documenti d where d.id = rinnovi.doc_id));
drop policy if exists no_tecnico on public.rinnovi;
create policy no_tecnico on public.rinnovi as restrictive for all to authenticated
  using (not (select public.is_tecnico())) with check (not (select public.is_tecnico()));
revoke all on public.rinnovi from anon, public;
revoke insert, update, delete, truncate on public.rinnovi from authenticated;
grant select on public.rinnovi to authenticated;

-- 2) disdetta -----------------------------------------------------------------------------------------
create or replace function public.rinnovo_disdetta(p_doc text, p_richiesta date, p_fine date, p_nota text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
-- v4.36 (3n)
declare d public.documenti; r public.rinnovi; chi text := coalesce(auth.jwt() ->> 'email', '');
        v_vin int; v_pre int; v_inizio date; v_vfine date;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if public.is_tecnico() then raise exception 'operazione non consentita'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = auth.uid() or public.is_team()) then raise exception 'documento non accessibile'; end if;
  if not (public.is_admin() or d.owner = auth.uid()) then
    raise exception 'la disdetta la registrano gli amministratori o l''autore del documento'; end if;
  if not (d.status = 'firmato' or (d.tipo = 'pagamento' and d.status = 'inviato')) then raise exception 'documento non firmato'; end if;
  if jsonb_typeof(d.payload -> 'abb') is distinct from 'object'
     or coalesce(d.payload -> 'pay' ->> 'mode', 'classica') = 'noleggio'
     or not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(d.payload -> 'sw') = 'array' then d.payload -> 'sw' else '[]'::jsonb end) x
                    where x ->> 'rinnovo' = 'tacito' and x ->> 'tipo' in ('Abbonamento', 'Annuale')) then
    raise exception 'il documento non ha righe senza scadenza'; end if;
  if p_richiesta is null or p_richiesta > current_date + 1 or p_richiesta < current_date - 400 then raise exception 'data della disdetta non valida'; end if;
  if length(coalesce(p_nota, '')) > 300 then raise exception 'nota troppo lunga (max 300)'; end if;
  v_vin := coalesce((d.payload -> 'abb' ->> 'vincolo')::int, 12);
  v_pre := coalesce((d.payload -> 'abb' ->> 'preavviso')::int, 60);
  begin v_inizio := (d.payload -> 'pay' -> 'custom' -> 0 ->> 'date')::date; exception when others then v_inizio := null; end;
  v_inizio := coalesce(v_inizio, d.data);
  v_vfine := (v_inizio + make_interval(months => v_vin))::date;
  -- la fine la calcola l'app (con Stripe la ricalcola lp-pagamenti dall'ancora): qui i limiti
  -- (fine: al più un periodo annuale dopo il più tardi fra vincolo e preavviso, con un margine per l'avvio su Stripe)
  if p_fine is null or p_fine < v_vfine or p_fine < p_richiesta + v_pre or p_fine > greatest(v_vfine, p_richiesta + v_pre) + 430 then
    raise exception 'data di fine non coerente con vincolo e preavviso'; end if;
  select * into r from public.rinnovi where doc_id = p_doc;
  if found and r.fine is not null and not public.is_admin() then
    raise exception 'disdetta già registrata: la cambia un amministratore'; end if;
  insert into public.rinnovi (doc_id, disdetta_il, fine, nota, registrata_da, registrata_at, stripe, eventi)
  values (p_doc, p_richiesta, p_fine, nullif(trim(coalesce(p_nota, '')), ''), chi, now(), null,
          jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'disdetta', 'il', p_richiesta, 'fine', p_fine, 'da', chi)))
  on conflict (doc_id) do update
    set disdetta_il = excluded.disdetta_il, fine = excluded.fine, nota = excluded.nota, registrata_da = excluded.registrata_da,
        registrata_at = excluded.registrata_at, stripe = null, updated_at = now(),
        eventi = jsonb_path_query_array(excluded.eventi || rinnovi.eventi, '$[0 to 99]')
  returning * into r;
  perform public._doc_event(p_doc, 'abbonamento_disdetta', '', '', chi,
    jsonb_build_object('il', p_richiesta, 'fine', p_fine, 'nota', nullif(trim(coalesce(p_nota, '')), '')));
  return to_jsonb(r);
end $$;

create or replace function public.rinnovo_disdetta_annulla(p_doc text, p_motivo text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
-- v4.36 (3n)
declare r public.rinnovi; chi text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_admin() then raise exception 'solo gli amministratori annullano una disdetta'; end if;
  if length(coalesce(p_motivo, '')) > 300 then raise exception 'motivo troppo lungo (max 300)'; end if;
  select * into r from public.rinnovi where doc_id = p_doc;
  if not found or r.fine is null then raise exception 'nessuna disdetta da annullare'; end if;
  update public.rinnovi
     set disdetta_il = null, fine = null, stripe = null, updated_at = now(),
         eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'disdetta_annullata',
                    'era', r.fine, 'motivo', nullif(trim(coalesce(p_motivo, '')), ''), 'da', chi)) || eventi, '$[0 to 99]')
   where doc_id = p_doc returning * into r;
  perform public._doc_event(p_doc, 'abbonamento_disdetta_annullata', '', '', chi,
    jsonb_build_object('motivo', nullif(trim(coalesce(p_motivo, '')), '')));
  return to_jsonb(r);
end $$;

revoke all on function public.rinnovo_disdetta(text, date, date, text) from public, anon;
grant execute on function public.rinnovo_disdetta(text, date, date, text) to authenticated;
revoke all on function public.rinnovo_disdetta_annulla(text, text) from public, anon;
grant execute on function public.rinnovo_disdetta_annulla(text, text) to authenticated;

-- 3) Area Cliente: disdette dei documenti del cliente ----------------------------------------------------
create or replace function public.portale_apri(p_token text, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
-- v4.36 (3n): anche le disdette dei contratti senza scadenza (solo data di fine)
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
        from public.portale_contenuti x where x.attivo), '[]'::jsonb),
    -- v4.31: coperture di assistenza registrate a mano nella scheda. Al cliente vanno solo pacchetto e date:
    -- niente note interne né chi le ha registrate.
    'coperture', coalesce((select jsonb_agg(jsonb_build_object('pacchetto', a ->> 'pacchetto', 'dal', a ->> 'dal', 'al', a ->> 'al'))
        from jsonb_array_elements(case when jsonb_typeof(c.assistenza) = 'array' then c.assistenza else '[]'::jsonb end) a
        where jsonb_typeof(a) = 'object' and coalesce(a ->> 'al', '') ~ '^\d{4}-\d{2}-\d{2}$'), '[]'::jsonb),
    -- v4.36: contratti senza scadenza disdetti: al cliente solo la data di fine (niente note né autore)
    'rinnovi', coalesce((select jsonb_agg(jsonb_build_object('doc_id', r.doc_id, 'fine', r.fine))
        from public.rinnovi r where r.doc_id = any(ids) and r.fine is not null), '[]'::jsonb));
end $$;

-- 4) scheda del tecnico: coperture dei contratti firmati -------------------------------------------------------------
create or replace function public._coperture_doc(p_ragione text, p_piva text) returns jsonb
language sql stable set search_path = public as $$
  -- v4.36 (3n): coperture di assistenza dei contratti firmati di un cliente, come coperture() dell'app: stesso cliente
  -- (P.IVA, oppure ragione sociale se manca), righe Update & Supporto non opzionali, dalla firma per i mesi della riga
  -- (vuoti: durata del noleggio o 12); righe senza scadenza fino alla disdetta (9999-12-31 = fino a disdetta).
  with docs as (
    select d.id, d.payload p,
           left(coalesce(d.payload #>> '{sign,acc,tsIso}', d.payload #>> '{sign,vess,tsIso}', d.payload #>> '{sign,mand,tsIso}',
                         d.payload #>> '{meta,signedCopy,dataFirma}', d.payload #>> '{meta,signedCopy,ts}', d.payload #>> '{head,data}', d.data::text, ''), 10) as dal
      from public.documenti d
     where d.status = 'firmato' and coalesce(d.tipo, 'ordine') <> 'pagamento'
       and case when upper(regexp_replace(coalesce(p_piva, ''), '[^A-Za-z0-9]', '', 'g')) <> ''
                 and upper(regexp_replace(coalesce(d.payload #>> '{cli,piva}', ''), '[^A-Za-z0-9]', '', 'g')) <> ''
                then upper(regexp_replace(p_piva, '[^A-Za-z0-9]', '', 'g')) = upper(regexp_replace(d.payload #>> '{cli,piva}', '[^A-Za-z0-9]', '', 'g'))
                else trim(coalesce(p_ragione, '')) <> ''
                 and lower(trim(coalesce(nullif(trim(d.payload #>> '{cli,ragione}'), ''), d.cliente, ''))) = lower(trim(p_ragione)) end
  ), righe as (
    select x.id, x.p, x.dal, r.v
      from docs x, jsonb_array_elements(case when jsonb_typeof(x.p -> 'sw') = 'array' then x.p -> 'sw' else '[]'::jsonb end) r(v)
     where x.dal ~ '^\d{4}-\d{2}-\d{2}$' and jsonb_typeof(r.v) = 'object' and trim(coalesce(r.v ->> 'nome', '')) <> ''
       and case when coalesce(r.v ->> 'cat', '') <> '' then r.v ->> 'cat' = 'update' else (r.v ->> 'nome') ~* '(update|support|assistenz|manutenz)' end
       and not (lower(coalesce(x.p #>> '{opz,on}', '')) = 'true' and coalesce(r.v ->> 'opz', '') in ('agg', 'dec'))
  )
  select coalesce(jsonb_agg(jsonb_build_object('pacchetto', trim(v ->> 'nome'), 'dal', dal,
           'al', case when v ->> 'rinnovo' = 'tacito' and v ->> 'tipo' in ('Abbonamento', 'Annuale') and jsonb_typeof(p -> 'abb') = 'object'
                           and coalesce(p #>> '{pay,mode}', 'classica') <> 'noleggio'
                      then coalesce((select (n.fine - 1)::text from public.rinnovi n where n.doc_id = righe.id and n.fine is not null), '9999-12-31')
                      else ((dal::date + make_interval(months => case
                              when coalesce(v ->> 'mesi', '') ~ '^[1-9][0-9]{0,2}$' then (v ->> 'mesi')::int
                              when coalesce(p #>> '{pay,mode}', '') = 'noleggio' and coalesce(p #>> '{pay,nol,mesi}', '') ~ '^[1-9][0-9]{0,2}$' then (p #>> '{pay,nol,mesi}')::int
                              else 12 end))::date - 1)::text end)), '[]'::jsonb)
    from righe
$$;
revoke all on function public._coperture_doc(text, text) from public, anon, authenticated;

create or replace function public.clienti_tecnico() returns jsonb
language plpgsql stable security definer set search_path = public as $$
-- (3m) · v4.36 (3n): anche le coperture di assistenza dei contratti firmati (coperture_doc: solo pacchetto e date)
begin
  perform public._team_solo();
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', c.id, 'ragione', c.ragione,
      'sede', c.sede, 'cap', c.cap, 'citta', c.citta, 'prov', c.prov,
      'dest', c.dest, 'dest_cap', c.dest_cap, 'dest_citta', c.dest_citta, 'dest_prov', c.dest_prov,
      'referente', c.referente, 'referente2', c.referente2, 'email', c.email, 'emails', c.emails, 'telefoni', c.telefoni,
      'assistenza', c.assistenza, 'coperture_doc', public._coperture_doc(c.ragione, c.piva)) order by lower(c.ragione))
    from public.clienti c where c.tipo = 'finale' and c.active), '[]'::jsonb);
end $$;
revoke all on function public.clienti_tecnico() from public, anon;
grant execute on function public.clienti_tecnico() to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  to_regclass('public.rinnovi') is not null                                                                             as tabella_rinnovi,
  (select relrowsecurity from pg_class where oid = 'public.rinnovi'::regclass)                                          as rls_attiva,
  exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'rinnovi' and policyname = 'no_tecnico')  as chiusa_ai_tecnici,
  not has_table_privilege('authenticated', 'public.rinnovi', 'insert')                                                   as niente_scritture_dirette,
  has_function_privilege('authenticated', 'public.rinnovo_disdetta(text, date, date, text)', 'execute')                  as disdetta_team,
  not has_function_privilege('anon', 'public.rinnovo_disdetta(text, date, date, text)', 'execute')                       as disdetta_chiusa_anon,
  pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) like '%v4.36 (3n)%'                           as portale_3n,
  pg_get_functiondef('public.clienti_tecnico()'::regprocedure) like '%v4.36 (3n)%'                                       as tecnico_3n,
  not has_function_privilege('authenticated', 'public._coperture_doc(text, text)', 'execute')                            as calcolo_interno,
  (select count(*) from backup.funzioni_20261216_3n) = 2                                                                 as copia_2_funzioni;
