-- Copia Commissioni · patch 3e (v4.26 · Stripe: anticipo + rate con addebito automatico) · 14/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
--
-- Perché (piano v4.26, approvato da Edoardo l'11/12/2026): con il pagamento digitale e il Piano Rateale non
-- modificato a mano (vendita classica e noleggio, solo documenti nuovi) il cliente non paga più ogni rata dal suo
-- link: l'anticipo resta un link una tantum (rata 0, pagamenti_quote) e le rate diventano un abbonamento Stripe
-- (pagamenti, piano.modello = 'abbonamento') con addebito automatico ogni 1, 2 o 3 mesi.
--
-- Cosa cambia (quattro funzioni esistenti, nessuna tabella):
--   1) pagamento_prepara: accetta il piano 'abbonamento' = anticipo (accontoC, centesimi compresi) + una voce di
--      rate (importoC × periodi, ogni 1/2/3 mesi, prima rata 'prima'). Solo documenti creati dal 14/12/2026 con
--      Piano Rateale e pagamento digitale. Somma: accontoC + unaTantumC (centesimi senza anticipo) + rate = totale.
--      L'anticipo già incassato (link della rata 0 o registrato a mano) non blocca il link delle rate.
--      Gli altri piani: identici a prima (patch 2z).
--   2) pagamento_quota_prepara: il link dell'anticipo del piano 'abbonamento' non chiude il link delle rate.
--      Le altre rate: identiche a prima (patch 3b).
--   3) pagamento_link (pagina del cliente dopo la firma): restituisce anche modello, prima rata e anticipo.
--   4) pagamento_registra: l'anticipo registrato a mano (bonifico, ecc.) non chiude il link delle rate automatiche.
--      Oltre l'anticipo: identica a prima (patch 3a).
-- Prima: copia delle definizioni in uso (backup.funzioni_20261214_3e). Si ferma se le funzioni in uso non sono
-- quelle attese (2z, 3b, 3a): niente viene modificato.
-- Idempotente. Indietro: sql/supabase_patch3e_indietro.sql (rimette le definizioni copiate).

begin;

-- 0) prerequisiti e funzioni attese ----------------------------------------------------------------
do $chk$
declare f text;
begin
  if to_regclass('public.pagamenti_quote') is null then raise exception 'Patch 3e: tabella public.pagamenti_quote assente (patch 3b). Niente modificato.'; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'documenti' and column_name = 'created_at') then
    raise exception 'Patch 3e: colonna public.documenti.created_at assente. Niente modificato.'; end if;
  select pg_get_functiondef('public.pagamento_prepara(text, jsonb)'::regprocedure) into f;
  if f not like '%v4.17 (2z)%' and f not like '%v4.26 (3e)%' then raise exception 'Patch 3e: pagamento_prepara in uso non è quella della patch 2z. Niente modificato.'; end if;
  select pg_get_functiondef('public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)'::regprocedure) into f;
  if f not like '%v4.19 (3b)%' and f not like '%v4.26 (3e)%' then raise exception 'Patch 3e: pagamento_quota_prepara in uso non è quella della patch 3b. Niente modificato.'; end if;
  select pg_get_functiondef('public.pagamento_registra(text, date, bigint, text, text, text, bigint)'::regprocedure) into f;
  if f not like '%v4.18 (3a)%' and f not like '%v4.26 (3e)%' then raise exception 'Patch 3e: pagamento_registra in uso non è quella della patch 3a. Niente modificato.'; end if;
end
$chk$;

-- copia delle definizioni in uso (solo la prima volta: rieseguendo la patch resta la copia originale)
create schema if not exists backup;
create table if not exists backup.funzioni_20261214_3e as
  select p.proname, pg_get_functiondef(p.oid) as def, now() as at
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname in ('pagamento_prepara', 'pagamento_quota_prepara', 'pagamento_link', 'pagamento_registra');

-- 1) pagamento_prepara -------------------------------------------------------------------------------
create or replace function public.pagamento_prepara(p_doc text, p_piano jsonb)
returns text language plpgsql security definer set search_path to 'public','extensions' as $function$
declare d public.documenti; imp jsonb; x public.pagamenti; tok text;
        v_imp bigint; v_tot bigint; v_una bigint; v_somma bigint; r jsonb; n int := 0; intv text := null; per int := null;
        v_rate boolean := coalesce(p_piano->>'modello', '') = 'abbonamento'; v_acc bigint := 0; v_ogni int; v_prima date;
begin
  /* v4.17 (2z): anche richieste di pagamento inviate; mai i preventivi
     v4.26 (3e): piano 'abbonamento' = anticipo (link della rata 0) + rate con addebito automatico ogni 1/2/3 mesi */
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'solo il team Lotus Pecas'; end if;
  select valore into imp from public.impostazioni where chiave = 'stripe';
  if not coalesce((imp->>'on')::boolean, false) then raise exception 'modulo Stripe non attivo'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found then raise exception 'documento non trovato'; end if;
  if d.tipo = 'preventivo' then raise exception 'il preventivo non si paga: serve l''ordine o una richiesta di pagamento'; end if;
  if d.tipo = 'pagamento' then
    if d.status <> 'inviato' then raise exception 'richiesta di pagamento non inviata (o annullata)'; end if;
  elsif d.status not in ('emesso','firmato') then raise exception 'documento non emesso'; end if;
  if exists (select 1 from public.utenti_profilo u where u.user_id = d.owner and u.tipo <> 'team') then
    raise exception 'pagamento digitale riservato alla vendita diretta del team';
  end if;
  v_imp := (p_piano->>'impC')::bigint;
  v_tot := (p_piano->>'totaleC')::bigint;
  v_una := (p_piano->>'unaTantumC')::bigint;
  if v_imp is null or v_tot is null or v_una is null or v_una < 0 then raise exception 'piano non valido'; end if;
  if v_rate then
    if d.created_at < timestamptz '2026-12-14 00:00:00+01' then raise exception 'rate automatiche solo per i documenti creati dalla v4.26'; end if;
    if coalesce(d.payload->'pay'->>'plan', '') <> 'rateale' or coalesce(d.payload->'pay'->>'method', '') <> 'stripe' then
      raise exception 'rate automatiche: servono il Piano Rateale e il pagamento digitale'; end if;
    v_acc := coalesce((p_piano->>'accontoC')::bigint, 0);
    if v_acc < 0 then raise exception 'piano non valido'; end if;
    if v_acc > 0 and v_una <> 0 then raise exception 'rate automatiche: con l''anticipo i centesimi di arrotondamento stanno nell''anticipo'; end if;
    if jsonb_typeof(p_piano->'ricorrenti') is distinct from 'array' or jsonb_array_length(p_piano->'ricorrenti') <> 1 then
      raise exception 'rate automatiche: una sola voce di rate'; end if;
    v_ogni := (p_piano->'ricorrenti'->0->>'ogni')::int;
    if coalesce(v_ogni, 0) not in (1, 2, 3) or (p_piano->'ricorrenti'->0->>'intervallo') is distinct from 'month' then
      raise exception 'rate automatiche: cadenza di 1, 2 o 3 mesi'; end if;
    begin v_prima := (p_piano->>'prima')::date; exception when others then v_prima := null; end;
    if v_prima is null or v_prima < date '2020-01-01' or v_prima > current_date + 3650 then
      raise exception 'rate automatiche: data della prima rata non valida'; end if;
  end if;
  -- incassi registrati: bloccano il link, salvo l'anticipo del piano con rate automatiche
  if exists (select 1 from public.incassi i where i.doc_id = p_doc
             and (i.stato = 'incassato' or coalesce(i.incassato_c, 0) > v_acc
                  or (not v_rate and (i.stato = 'parziale' or coalesce(i.incassato_c, 0) > 0)))) then
    raise exception 'documento già incassato a mano, in tutto o in parte: il link non si può creare';
  end if;
  if round(v_imp / 100.0) <> coalesce(d.importo, -1) then raise exception 'piano non coerente con il documento'; end if;
  if v_tot <> v_imp + round(v_imp * 0.22) then raise exception 'totale del piano non coerente'; end if;
  v_somma := v_una + v_acc;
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
                       'modalita', coalesce(d.payload->'pay'->>'mode','classica'), 'stato_doc', d.status, 'tipo', d.tipo)
    || case when v_rate then jsonb_build_object('modello', 'abbonamento', 'anticipo_c', v_acc, 'rate', per, 'ogni', v_ogni, 'prima', v_prima)
            else '{}'::jsonb end);
  return tok;
end $function$;

-- 2) pagamento_quota_prepara ----------------------------------------------------------------------------
create or replace function public.pagamento_quota_prepara(p_doc text, p_quota integer, p_voce text, p_scadenza date,
                                                          p_importo_c bigint, p_coperto_c bigint, p_totale_c bigint, p_imp_c bigint)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
-- v4.19 (3b) · v4.26 (3e): l'anticipo del piano con rate automatiche convive con il link delle rate
declare d public.documenti; imp jsonb; x public.pagamenti; q public.pagamenti_quote; y public.incassi;
        tok text; chiusa text := null; chi text := coalesce(auth.jwt() ->> 'email', ''); v_anticipo boolean := false;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'solo il team Lotus Pecas'; end if;
  select valore into imp from public.impostazioni where chiave = 'stripe';
  if not coalesce((imp->>'on')::boolean, false) then raise exception 'modulo Stripe non attivo'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found then raise exception 'documento non trovato'; end if;
  if d.tipo = 'preventivo' then raise exception 'il preventivo non si paga: serve l''ordine o una richiesta di pagamento'; end if;
  if d.tipo = 'pagamento' then
    if d.status <> 'inviato' then raise exception 'richiesta di pagamento non inviata (o annullata)'; end if;
  elsif d.status not in ('emesso','firmato') then raise exception 'documento non emesso'; end if;
  if exists (select 1 from public.utenti_profilo u where u.user_id = d.owner and u.tipo <> 'team') then
    raise exception 'pagamento digitale riservato alla vendita diretta del team';
  end if;
  if p_quota is null or p_quota < 0 or p_quota > 199 then raise exception 'rata non valida'; end if;
  if p_imp_c is null or p_totale_c is null or round(p_imp_c / 100.0) <> coalesce(d.importo, -1) then raise exception 'importi non coerenti con il documento'; end if;
  if p_totale_c <> p_imp_c + round(p_imp_c * 0.22) then raise exception 'totale non coerente'; end if;
  if p_importo_c is null or p_importo_c <= 0 then raise exception 'importo della rata non valido'; end if;
  if p_coperto_c is null or p_coperto_c < p_importo_c or p_coperto_c > p_totale_c then raise exception 'rata non coerente con il piano'; end if;
  if length(coalesce(p_voce, '')) > 80 then raise exception 'descrizione della rata troppo lunga (max 80)'; end if;
  if p_scadenza is not null and (p_scadenza < date '2020-01-01' or p_scadenza > current_date + 3650) then raise exception 'scadenza non valida'; end if;

  select * into y from public.incassi where doc_id = p_doc;
  if coalesce(y.incassato_c, 0) >= p_coperto_c then raise exception 'rata già pagata'; end if;

  select * into x from public.pagamenti where doc_id = p_doc;
  -- v4.26: anticipo del piano con rate automatiche (rata 0 con l'importo dell'anticipo del link delle rate)
  if found and x.stato <> 'annullato' and coalesce(x.piano->>'modello', '') = 'abbonamento'
     and coalesce((x.piano->>'accontoC')::bigint, 0) > 0 and p_quota = coalesce((x.piano->>'quota')::int, 0) then
    if p_coperto_c <> (x.piano->>'accontoC')::bigint then raise exception 'anticipo non coerente con il link delle rate'; end if;
    v_anticipo := true;
  end if;
  -- link unico del documento: se non è avviato si chiude (si passa ai link per rata), altrimenti ci si ferma
  if found and x.stato <> 'annullato' and not v_anticipo then
    if x.stato not in ('da_pagare', 'link_aperto', 'fallito') or x.stripe_sub is not null or coalesce(x.incassato_c, 0) > 0 then
      raise exception 'pagamento unico già avviato su Stripe: le rate non si possono pagare con link separati'; end if;
    chiusa := x.sessione;
    update public.pagamenti
       set stato = 'annullato', sessione_url = null, sessione_scade = null, updated_at = now(),
           eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'sostituito_da_link_per_rata', 'da', chi))
                    || coalesce(eventi, '[]'::jsonb), '$[0 to 99]')
     where doc_id = p_doc;
    perform public._doc_event(p_doc, 'pagamento_link_chiuso', 'stripe', '', chi, jsonb_build_object('motivo', 'link per rata'));
  end if;

  select * into q from public.pagamenti_quote where doc_id = p_doc and quota = p_quota;
  if found then
    if q.stato in ('in_elaborazione', 'pagato', 'rimborsato', 'contestato') then raise exception 'rata già avviata su Stripe'; end if;
    if q.stato = 'link_aperto' and (q.importo_c <> p_importo_c or q.coperto_c <> p_coperto_c) then chiusa := coalesce(chiusa, q.sessione); end if;
    update public.pagamenti_quote
       set voce = nullif(trim(coalesce(p_voce, '')), ''), scadenza = p_scadenza, importo_c = p_importo_c, coperto_c = p_coperto_c,
           totale_c = p_totale_c, updated_at = now(),
           stato = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then 'link_aperto' else 'da_pagare' end,
           sessione = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then q.sessione else null end,
           sessione_url = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then q.sessione_url else null end,
           sessione_scade = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then q.sessione_scade else null end
     where doc_id = p_doc and quota = p_quota;
    tok := q.token;
  else
    tok := encode(extensions.gen_random_bytes(24), 'hex');
    insert into public.pagamenti_quote(doc_id, quota, token, stato, voce, scadenza, importo_c, coperto_c, totale_c, creato_da)
    values (p_doc, p_quota, tok, 'da_pagare', nullif(trim(coalesce(p_voce, '')), ''), p_scadenza, p_importo_c, p_coperto_c, p_totale_c, chi);
  end if;
  perform public._doc_event(p_doc, 'pagamento_quota_preparato', 'stripe', '', chi,
    jsonb_build_object('quota', p_quota, 'voce', p_voce, 'importo_c', p_importo_c, 'scadenza', p_scadenza, 'tipo', d.tipo, 'stato_doc', d.status)
    || case when v_anticipo then jsonb_build_object('anticipo', true) else '{}'::jsonb end);
  return jsonb_build_object('token', tok, 'sessione_da_chiudere', chiusa);
end $function$;

-- 3) pagina del cliente: link unico con modello, prima rata e anticipo ---------------------------------
create or replace function public.pagamento_link(p_token text, p_pin text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
-- v4.26 (3e): anche modello, prima rata e anticipo (piano con rate automatiche)
declare r jsonb; x public.pagamenti;
begin
  r := public._share_check(p_token, p_pin);
  if r ? 'error' then return r; end if;
  select * into x from public.pagamenti where doc_id = r->>'id';
  if not found then return '{}'::jsonb; end if;
  return jsonb_build_object('token', x.token, 'stato', x.stato, 'primo_c', (x.piano->>'primoC')::bigint,
    'totale_c', x.importo_c, 'ricorrenti', coalesce(x.piano->'ricorrenti','[]'::jsonb),
    'modello', coalesce(x.piano->>'modello', ''), 'prima', x.piano->>'prima', 'anticipo_c', coalesce((x.piano->>'accontoC')::bigint, 0));
end $function$;

-- 4) pagamento registrato a mano: l'anticipo non chiude il link delle rate automatiche ------------------------
create or replace function public.pagamento_registra(p_doc text, p_data date, p_importo_c bigint, p_metodo text,
                                                     p_riferimento text, p_note text, p_totale_c bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
-- v4.18 (3a): anche le richieste di pagamento inviate (PG-); storico degli estremi fino a 200
-- v4.26 (3e): l'anticipo del piano con rate automatiche registrato a mano lascia aperto il link delle rate
declare d public.documenti; x public.pagamenti; y public.incassi; voce jsonb; nuovo bigint; st text;
        chiusa text := null; chi text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = auth.uid() or public.is_team() or public.is_member(d.id)) then
    raise exception 'documento non accessibile'; end if;
  if not (d.status = 'firmato' or (d.tipo = 'pagamento' and d.status = 'inviato')) then
    raise exception 'documento non firmato'; end if;
  if p_metodo not in ('bonifico', 'riba', 'sdd', 'assegno', 'contanti', 'escrow', 'pos', 'altro') then
    raise exception 'metodo non valido'; end if;
  if p_importo_c is null or p_importo_c <= 0 then raise exception 'importo non valido'; end if;
  if p_totale_c is null or p_totale_c <= 0 then raise exception 'totale non valido'; end if;
  if p_data is null or p_data > current_date + 1 or p_data < current_date - 3650 then raise exception 'data non valida'; end if;
  if length(coalesce(p_riferimento, '')) > 80 then raise exception 'riferimento troppo lungo (max 80)'; end if;
  if length(coalesce(p_note, '')) > 300 then raise exception 'nota troppo lunga (max 300)'; end if;

  select * into y from public.incassi where doc_id = p_doc;
  if coalesce(y.incassato_c, 0) >= p_totale_c then raise exception 'documento già saldato'; end if;

  -- link Stripe ancora aperto: si chiude, il documento passa agli incassi manuali
  -- (v4.26: salvo l'anticipo del piano con rate automatiche, entro il suo importo)
  select * into x from public.pagamenti where doc_id = p_doc;
  if found and x.stato <> 'annullato'
     and not (coalesce(x.piano->>'modello', '') = 'abbonamento'
              and coalesce(y.incassato_c, 0) + p_importo_c <= coalesce((x.piano->>'accontoC')::bigint, 0)) then
    if not public.is_team() then raise exception 'pagamento digitale: solo il team'; end if;
    if x.stato not in ('da_pagare', 'link_aperto', 'fallito') or x.stripe_sub is not null then
      raise exception 'pagamento già avviato su Stripe: si registra dalla sezione Stripe'; end if;
    chiusa := x.sessione;
    update public.pagamenti
       set stato = 'annullato', sessione_url = null, sessione_scade = null, updated_at = now(),
           eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'pagato_fuori_stripe',
                      'metodo', p_metodo, 'riferimento', nullif(trim(coalesce(p_riferimento, '')), ''), 'da', chi))
                    || coalesce(eventi, '[]'::jsonb), '$[0 to 99]')
     where doc_id = p_doc;
  end if;

  voce := jsonb_build_object('at', now(), 'data', p_data, 'importo_c', p_importo_c, 'metodo', p_metodo,
            'riferimento', nullif(trim(coalesce(p_riferimento, '')), ''), 'note', nullif(trim(coalesce(p_note, '')), ''), 'da', chi);
  nuovo := least(coalesce(y.incassato_c, 0) + p_importo_c, p_totale_c);
  st := case when nuovo >= p_totale_c then 'incassato' else 'parziale' end;
  insert into public.incassi (doc_id, stato, incassato_c, incassato_il, estremi)
  values (p_doc, st, nuovo, p_data, jsonb_build_array(voce))
  on conflict (doc_id) do update
    set stato = st, incassato_c = nuovo,
        incassato_il = greatest(coalesce(incassi.incassato_il, p_data), p_data),
        estremi = jsonb_path_query_array(jsonb_build_array(voce) || incassi.estremi, '$[0 to 199]')
  returning * into y;
  perform public._doc_event(p_doc, 'pagamento_registrato', p_metodo, '', chi, voce - 'at' - 'da');
  return jsonb_build_object('incasso', to_jsonb(y), 'sessione_da_chiudere', chiusa);
end $$;

-- permessi (come prima) ------------------------------------------------------------------------------
revoke execute on function public.pagamento_prepara(text, jsonb) from public, anon;
grant execute on function public.pagamento_prepara(text, jsonb) to authenticated;
revoke all on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) from public, anon;
grant execute on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) to authenticated;
revoke execute on function public.pagamento_link(text, text) from public;
grant execute on function public.pagamento_link(text, text) to anon, authenticated;
revoke all on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) from public, anon;
grant execute on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  (select count(*) from backup.funzioni_20261214_3e) = 4                                                                      as copia_4_funzioni,
  pg_get_functiondef('public.pagamento_prepara(text, jsonb)'::regprocedure) like '%v4.26 (3e)%'                               as prepara_3e,
  pg_get_functiondef('public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)'::regprocedure) like '%v4.26 (3e)%' as quota_3e,
  pg_get_functiondef('public.pagamento_link(text, text)'::regprocedure) like '%v4.26 (3e)%'                                  as link_3e,
  pg_get_functiondef('public.pagamento_registra(text, date, bigint, text, text, text, bigint)'::regprocedure) like '%v4.26 (3e)%' as registra_3e,
  not has_function_privilege('anon', 'public.pagamento_prepara(text, jsonb)', 'execute')                                    as prepara_chiusa_anon,
  has_function_privilege('authenticated', 'public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)', 'execute') as quota_team,
  has_function_privilege('anon', 'public.pagamento_link(text, text)', 'execute')                                            as link_cliente;
