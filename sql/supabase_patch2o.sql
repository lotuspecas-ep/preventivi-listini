-- =====================================================================
-- Copia Commissioni · patch 2o · Dettaglio pagamenti, fatture, link per tutte le offerte firmate (v4.8)
-- richiede la 2n · idempotente (si può rieseguire) · nessun dato esistente cancellato
--
-- 1) pagamenti.incassato_il : quando è arrivato l'ultimo incasso Stripe (lo scrive il webhook);
--                             per i pagamenti già ricevuti si ricava dagli eventi salvati.
-- 2) incassi.fattura        : riferimento alla fattura elettronica del documento
--                             {stato, numero, data, importo_c, inviata_il, link, note, agg_da, agg_il}
--                             stato: da_emettere | emessa | inviata | consegnata | scartata
--                             La scrive chi vede il documento (stesse regole di incassi).
-- 3) pagamento_prepara      : il link Stripe si crea anche per il NOLEGGIO (canoni mensili per la
--                             durata del contratto); mai su un documento già incassato a mano, in tutto
--                             o in parte. Restano: solo team, vendita diretta, documento emesso o firmato,
--                             piano che copre esattamente il totale del documento.
-- Backup della funzione sostituita: backup.funzioni_20261203_2o
-- L'impronta dei documenti non cambia: incassi e pagamenti stanno fuori da documenti.payload.
-- =====================================================================

-- 0) GUARDIA ------------------------------------------------------------
do $guard$
begin
  if to_regclass('public.incassi') is null or to_regclass('public.pagamenti') is null
     or to_regprocedure('public.pagamento_prepara(text,jsonb)') is null then
    raise exception 'Patch 2o: applicare prima le patch 2m e 2n.';
  end if;
end
$guard$;

-- BACKUP della funzione che viene sostituita (solo la prima volta) ---------
create schema if not exists backup;
do $bk$
begin
  if to_regclass('backup.funzioni_20261203_2o') is null then
    create table backup.funzioni_20261203_2o as
      select p.proname::text as nome, pg_get_function_identity_arguments(p.oid) as argomenti,
             pg_get_functiondef(p.oid) as definizione, now() as salvata_il
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'public' and p.proname = 'pagamento_prepara';
  end if;
end
$bk$;
revoke all on all tables in schema backup from anon, authenticated;

-- 1) DATA DELL'ULTIMO INCASSO STRIPE ------------------------------------------
alter table public.pagamenti add column if not exists incassato_il timestamptz;
update public.pagamenti p set incassato_il = (
    select max((e->>'at')::timestamptz)
    from jsonb_array_elements(coalesce(p.eventi, '[]'::jsonb)) e
    where e->>'tipo' in ('invoice.paid', 'checkout.session.async_payment_succeeded', 'checkout.session.completed'))
  where p.incassato_il is null and coalesce(p.incassato_c, 0) > 0;

-- 2) FATTURA ---------------------------------------------------------------
alter table public.incassi add column if not exists fattura jsonb;
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'incassi_fattura_ck') then
    alter table public.incassi add constraint incassi_fattura_ck check (
      fattura is null or (
        jsonb_typeof(fattura) = 'object'
        and octet_length(fattura::text) <= 4000
        and coalesce(fattura->>'stato', '') in ('da_emettere', 'emessa', 'inviata', 'consegnata', 'scartata')
        and (fattura->'importo_c' is null or jsonb_typeof(fattura->'importo_c') = 'number')
      ));
  end if;
end
$ck$;

-- 3) LINK STRIPE: anche per il noleggio, mai su documenti incassati a mano -----
create or replace function public.pagamento_prepara(p_doc text, p_piano jsonb)
returns text language plpgsql security definer set search_path to 'public','extensions' as $function$
declare d public.documenti; imp jsonb; x public.pagamenti; tok text;
        v_imp bigint; v_tot bigint; v_una bigint; v_somma bigint; r jsonb; n int := 0; intv text := null; per int := null;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'solo il team Lotus Pecas'; end if;
  select valore into imp from public.impostazioni where chiave = 'stripe';
  if not coalesce((imp->>'on')::boolean, false) then raise exception 'modulo Stripe non attivo'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found then raise exception 'documento non trovato'; end if;
  -- v4.8: vendita classica e noleggio; nessun vincolo sul metodo scelto nell'offerta
  if d.status not in ('emesso','firmato') then raise exception 'documento non emesso'; end if;
  if exists (select 1 from public.utenti_profilo u where u.user_id = d.owner and u.tipo <> 'team') then
    raise exception 'pagamento digitale riservato alla vendita diretta del team';
  end if;
  if exists (select 1 from public.incassi i where i.doc_id = p_doc
             and (i.stato in ('parziale','incassato') or coalesce(i.incassato_c, 0) > 0)) then
    raise exception 'documento già incassato a mano, in tutto o in parte: il link non si può creare';
  end if;
  v_imp := (p_piano->>'impC')::bigint;
  v_tot := (p_piano->>'totaleC')::bigint;
  v_una := (p_piano->>'unaTantumC')::bigint;
  if v_imp is null or v_tot is null or v_una is null or v_una < 0 then raise exception 'piano non valido'; end if;
  if round(v_imp / 100.0) <> coalesce(d.importo, -1) then raise exception 'piano non coerente con il documento'; end if;
  if v_tot <> v_imp + round(v_imp * 0.22) then raise exception 'totale del piano non coerente'; end if;
  v_somma := v_una;
  for r in select * from jsonb_array_elements(coalesce(p_piano->'ricorrenti','[]'::jsonb)) loop
    n := n + 1;
    if (r->>'importoC')::bigint <= 0 or (r->>'periodi')::int < 2 or (r->>'intervallo') not in ('month','year') then
      raise exception 'canone non valido'; end if;
    if intv is not null and (intv <> r->>'intervallo' or per <> (r->>'periodi')::int) then
      raise exception 'i canoni devono avere stessa cadenza e durata'; end if;
    intv := r->>'intervallo'; per := (r->>'periodi')::int;
    v_somma := v_somma + (r->>'importoC')::bigint * (r->>'periodi')::int;
  end loop;
  if v_somma <> v_tot then raise exception 'il piano non copre il totale del documento'; end if;

  select * into x from public.pagamenti where doc_id = p_doc;
  if found and x.stato in ('in_elaborazione','pagato','rimborsato','contestato') then
    raise exception 'pagamento già avviato: non si può modificare';
  end if;
  tok := coalesce(x.token, encode(extensions.gen_random_bytes(24), 'hex'));
  insert into public.pagamenti(doc_id, token, stato, piano, importo_c, creato_da)
  values (p_doc, tok, 'da_pagare', p_piano, v_tot, coalesce(auth.jwt() ->> 'email',''))
  on conflict (doc_id) do update set piano = excluded.piano, importo_c = excluded.importo_c,
    stato = 'da_pagare', sessione = null, sessione_url = null, sessione_scade = null, updated_at = now();
  perform public._doc_event(p_doc, 'pagamento_preparato', 'stripe', '', coalesce(auth.jwt() ->> 'email',''),
    jsonb_build_object('totale_c', v_tot, 'canoni', n, 'metodo_offerta', coalesce(d.payload->'pay'->>'method',''),
                       'modalita', coalesce(d.payload->'pay'->>'mode','classica'), 'stato_doc', d.status));
  return tok;
end $function$;
revoke execute on function public.pagamento_prepara(text, jsonb) from public, anon;
grant execute on function public.pagamento_prepara(text, jsonb) to authenticated;

-- 4) CONTROLLI ------------------------------------------------------------
do $chk$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'pagamenti' and column_name = 'incassato_il') then
    raise exception 'Patch 2o: colonna pagamenti.incassato_il mancante'; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'incassi' and column_name = 'fattura') then
    raise exception 'Patch 2o: colonna incassi.fattura mancante'; end if;
  if to_regclass('backup.funzioni_20261203_2o') is null then raise exception 'Patch 2o: backup mancante'; end if;
  raise notice 'Patch 2o applicata: incassato_il, fattura, link Stripe anche per il noleggio.';
end
$chk$;
