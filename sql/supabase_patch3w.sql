-- =====================================================================
-- Copia Commissioni · patch 3w · Stripe per i servizi pagati a parte e anticipo a rate con le rate automatiche (app v4.42) · 18/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3w_indietro.sql
--
-- Cosa cambia:
--   1) pagamenti_quote: la quota può essere anche 900–999 (scadenze dei servizi pagati a parte, come nell'app: SPA_Q0 = 900).
--      Per queste righe coperto_c e totale_c sono degli incassi dei servizi (incassi.spa), non dell'ordine.
--   2) pagamento_spa_quota_prepara(...): link Stripe di una scadenza dei servizi (solo team, modulo Stripe attivo, ordine firmato
--      con i servizi pagati con il pagamento digitale). Non tocca il link dell'ordine né le sue rate.
--   3) pagamento_quota_incassa: una quota da 900 in su si registra negli incassi dei servizi (incassi.spa, metodo stripe);
--      le altre come prima.
--   4) pagamento_quota_link (pagina del cliente dopo la firma): solo le quote dell'ordine, come prima.
--   5) pagamento_quota_prepara: l'anticipo del piano con rate automatiche può essere in più quote (piano.antN, 2–6):
--      ogni quota dell'anticipo convive con il link delle rate; senza antN tutto come la 3e.
--   6) _notifica_vede: ordine firmato, preventivo accettato o rifiutato si vedono anche da chi era collegato quando è successo
--      (es. cliente che firma con link e PIN su un dispositivo dove un collega ha l'accesso: oggi l'avviso finiva a lui e non lo vedeva).
--      Il resto come la 3q. Vale anche per gli avvisi già registrati.
--   7) lp_db_versione: 3w. Copia delle 5 funzioni sostituite in backup.funzioni_20261218_3w.
-- Niente cambia per documenti, impronte, firme, incassi dell'ordine e link già creati.
-- Si ferma se manca la 3v o se le funzioni in uso non sono quelle attese (3b, 3e): niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
declare src text;
begin
  if to_regprocedure('public.lp_db_versione()') is null or coalesce(public.lp_db_versione() ->> 'patch', '') < '3v' then
    raise exception 'Patch 3w: serve la patch 3v. Niente modificato.'; end if;
  if to_regclass('public.pagamenti_quote') is null
     or not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'incassi' and column_name = 'spa') then
    raise exception 'Patch 3w: mancano pagamenti_quote o incassi.spa. Niente modificato.'; end if;
  select p.prosrc into src from pg_proc p where p.oid = to_regprocedure('public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)');
  if src is null or (position('v4.26 (3e)' in src) = 0 and position('v4.42 (3w)' in src) = 0) then
    raise exception 'Patch 3w: pagamento_quota_prepara non è quella attesa (3e). Niente modificato.'; end if;
  select p.prosrc into src from pg_proc p where p.oid = to_regprocedure('public.pagamento_quota_incassa(text, integer, bigint, date, text, text)');
  if src is null or position('v4.19 (3b)' in src) = 0 then
    raise exception 'Patch 3w: pagamento_quota_incassa non è quella attesa (3b). Niente modificato.'; end if;
  select p.prosrc into src from pg_proc p where p.oid = to_regprocedure('public.pagamento_quota_link(text, text)');
  if src is null or position('v4.19 (3b)' in src) = 0 then
    raise exception 'Patch 3w: pagamento_quota_link non è quella attesa (3b). Niente modificato.'; end if;
  select p.prosrc into src from pg_proc p where p.oid = to_regprocedure('public._notifica_vede(public.notifiche)');
  if src is null or (position('(3q)' in src) = 0 and position('(3w)' in src) = 0) then
    raise exception 'Patch 3w: _notifica_vede non è quella attesa (3q). Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261218_3w (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261218_3w enable row level security;
insert into backup.funzioni_20261218_3w (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid in ('public.lp_db_versione()'::regprocedure,
                 'public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)'::regprocedure,
                 'public.pagamento_quota_incassa(text, integer, bigint, date, text, text)'::regprocedure,
                 'public.pagamento_quota_link(text, text)'::regprocedure,
                 'public._notifica_vede(public.notifiche)'::regprocedure)
   and position('(3w)' in p.prosrc) = 0
on conflict (nome) do nothing;

-- 1) quote dei servizi: indici 900–999 ----------------------------------------------------------------------
alter table public.pagamenti_quote drop constraint if exists pagamenti_quote_ck;
alter table public.pagamenti_quote add constraint pagamenti_quote_ck check (
  stato in ('da_pagare','link_aperto','in_elaborazione','pagato','fallito','rimborsato','contestato','annullato')
  and (quota between 0 and 199 or quota between 900 and 999) and importo_c > 0 and coperto_c >= importo_c and totale_c >= coperto_c
  and token ~ '^[0-9a-f]{48}$');

-- 2) link Stripe di una scadenza dei servizi ----------------------------------------------------------------
create or replace function public.pagamento_spa_quota_prepara(p_doc text, p_quota integer, p_voce text, p_scadenza date,
                                                              p_importo_c bigint, p_coperto_c bigint, p_totale_c bigint)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
-- v4.42 (3w): servizi pagati a parte con il pagamento digitale, un link per scadenza (quote 900–999)
declare d public.documenti; imp jsonb; q public.pagamenti_quote; y public.incassi; inc bigint;
        tok text; chiusa text := null; chi text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'solo il team Lotus Pecas'; end if;
  select valore into imp from public.impostazioni where chiave = 'stripe';
  if not coalesce((imp->>'on')::boolean, false) then raise exception 'modulo Stripe non attivo'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found then raise exception 'documento non trovato'; end if;
  if d.tipo <> 'ordine' or d.status <> 'firmato' then raise exception 'documento non firmato'; end if;
  if exists (select 1 from public.utenti_profilo u where u.user_id = d.owner and u.tipo <> 'team') then
    raise exception 'pagamento digitale riservato alla vendita diretta del team';
  end if;
  if jsonb_typeof(d.payload -> 'spa' -> 'righe') is distinct from 'array' or jsonb_array_length(d.payload -> 'spa' -> 'righe') = 0 then
    raise exception 'il documento non ha servizi pagati a parte'; end if;
  if coalesce(d.payload -> 'spa' ->> 'met', '') <> 'stripe' then raise exception 'i servizi non si pagano con il pagamento digitale'; end if;
  if p_quota is null or p_quota < 900 or p_quota > 999 then raise exception 'scadenza dei servizi non valida'; end if;
  if p_totale_c is null or p_totale_c <= 0 then raise exception 'totale dei servizi non valido'; end if;
  if p_importo_c is null or p_importo_c <= 0 then raise exception 'importo della scadenza non valido'; end if;
  if p_coperto_c is null or p_coperto_c < p_importo_c or p_coperto_c > p_totale_c then raise exception 'scadenza non coerente con il piano dei servizi'; end if;
  if length(coalesce(p_voce, '')) > 80 then raise exception 'descrizione della scadenza troppo lunga (max 80)'; end if;
  if p_scadenza is not null and (p_scadenza < date '2020-01-01' or p_scadenza > current_date + 3650) then raise exception 'scadenza non valida'; end if;

  select * into y from public.incassi where doc_id = p_doc;
  inc := coalesce((case when jsonb_typeof(y.spa) = 'object' then y.spa ->> 'incassato_c' end)::bigint, 0);
  if inc >= p_coperto_c then raise exception 'scadenza già pagata'; end if;

  select * into q from public.pagamenti_quote where doc_id = p_doc and quota = p_quota;
  if found then
    if q.stato in ('in_elaborazione', 'pagato', 'rimborsato', 'contestato') then raise exception 'scadenza già avviata su Stripe'; end if;
    if q.stato = 'link_aperto' and (q.importo_c <> p_importo_c or q.coperto_c <> p_coperto_c) then chiusa := q.sessione; end if;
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
    jsonb_build_object('quota', p_quota, 'voce', p_voce, 'importo_c', p_importo_c, 'scadenza', p_scadenza, 'parte', 'servizi'));
  return jsonb_build_object('token', tok, 'sessione_da_chiudere', chiusa);
end $function$;

-- 3) pagamento riuscito su Stripe: le quote dei servizi negli incassi dei servizi ------------------------------
create or replace function public.pagamento_quota_incassa(p_doc text, p_quota integer, p_importo_c bigint, p_data date,
                                                          p_riferimento text, p_metodo text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
-- v4.19 (3b): chiamata solo dall'Edge Function lp-pagamenti con la chiave di servizio
-- v4.42 (3w): quote 900–999 (servizi pagati a parte) in incassi.spa; il resto come la 3b
declare q public.pagamenti_quote; y public.incassi; voce jsonb; nuovo bigint; st text; tot bigint; s jsonb; inc bigint;
begin
  select * into q from public.pagamenti_quote where doc_id = p_doc and quota = p_quota;
  if not found then raise exception 'rata senza link'; end if;
  if p_importo_c is null or p_importo_c = 0 then raise exception 'importo non valido'; end if;
  if p_data is null then p_data := current_date; end if;
  tot := q.totale_c;
  voce := jsonb_build_object('at', now(), 'data', p_data, 'importo_c', p_importo_c, 'metodo', 'stripe',
            'riferimento', nullif(left(trim(coalesce(p_riferimento, '')), 80), ''),
            'note', left(coalesce(q.voce, 'Rata ' || (p_quota + 1)) || case when p_importo_c < 0 then ' · rimborso' else '' end
                    || case p_metodo when 'card' then ' · carta' when 'sepa_debit' then ' · addebito SEPA' else '' end, 300),
            'quota', p_quota, 'da', 'Stripe');
  if p_quota >= 900 then
    select * into y from public.incassi where doc_id = p_doc for update;
    s := case when jsonb_typeof(y.spa) = 'object' then y.spa else '{}'::jsonb end;
    inc := coalesce((s ->> 'incassato_c')::bigint, 0);
    nuovo := greatest(0, least(inc + p_importo_c, tot));
    st := case when nuovo >= tot then 'incassato' when nuovo > 0 then 'parziale' else 'da_incassare' end;
    s := s || jsonb_build_object('stato', st, 'incassato_c', nuovo,
           'incassato_il', case when p_importo_c > 0 then greatest(coalesce((s ->> 'incassato_il')::date, p_data), p_data) else (s ->> 'incassato_il')::date end,
           'estremi', jsonb_path_query_array(jsonb_build_array(voce) || coalesce(s -> 'estremi', '[]'::jsonb), '$[0 to 199]'));
    insert into public.incassi (doc_id, spa) values (p_doc, s)
    on conflict (doc_id) do update set spa = excluded.spa
    returning * into y;
    perform public._doc_event(p_doc, case when p_importo_c > 0 then 'pagamento_registrato' else 'pagamento_rimborsato' end, 'stripe', '', 'Stripe',
      (voce - 'at' - 'da') || jsonb_build_object('parte', 'servizi'));
    return to_jsonb(y);
  end if;
  select * into y from public.incassi where doc_id = p_doc;
  nuovo := greatest(0, least(coalesce(y.incassato_c, 0) + p_importo_c, tot));
  st := case when nuovo >= tot then 'incassato' when nuovo > 0 then 'parziale' else 'da_incassare' end;
  insert into public.incassi (doc_id, stato, incassato_c, incassato_il, estremi)
  values (p_doc, st, nuovo, case when p_importo_c > 0 then p_data end, jsonb_build_array(voce))
  on conflict (doc_id) do update
    set stato = st, incassato_c = nuovo,
        incassato_il = case when p_importo_c > 0 then greatest(coalesce(incassi.incassato_il, p_data), p_data) else incassi.incassato_il end,
        estremi = jsonb_path_query_array(jsonb_build_array(voce) || incassi.estremi, '$[0 to 199]')
  returning * into y;
  perform public._doc_event(p_doc, case when p_importo_c > 0 then 'pagamento_registrato' else 'pagamento_rimborsato' end, 'stripe', '', 'Stripe', voce - 'at' - 'da');
  return to_jsonb(y);
end $function$;

-- 4) pagina del cliente dopo la firma: solo le quote dell'ordine ------------------------------------------------
create or replace function public.pagamento_quota_link(p_token text, p_pin text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
-- v4.19 (3b) · v4.42 (3w): esclusi i link dei servizi pagati a parte (quote 900–999)
declare r jsonb; q public.pagamenti_quote; inc bigint; n int;
begin
  r := public._share_check(p_token, p_pin);
  if r ? 'error' then return r; end if;
  select coalesce(incassato_c, 0) into inc from public.incassi where doc_id = r->>'id';
  inc := coalesce(inc, 0);
  select count(*) into n from public.pagamenti_quote where doc_id = r->>'id' and quota < 900;
  select * into q from public.pagamenti_quote
   where doc_id = r->>'id' and quota < 900 and stato in ('da_pagare', 'link_aperto', 'fallito') and coperto_c > inc
   order by quota limit 1;
  if not found then return '{}'::jsonb; end if;
  return jsonb_build_object('token', q.token, 'stato', q.stato, 'importo_c', least(q.importo_c, q.coperto_c - inc),
    'voce', q.voce, 'scadenza', q.scadenza, 'totale_c', q.totale_c, 'link', n);
end $function$;

-- 5) link di una rata o dell'anticipo: anticipo anche in più quote (piano.antN) ---------------------------------
create or replace function public.pagamento_quota_prepara(p_doc text, p_quota integer, p_voce text, p_scadenza date,
                                                          p_importo_c bigint, p_coperto_c bigint, p_totale_c bigint, p_imp_c bigint)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
-- v4.19 (3b) · v4.26 (3e): l'anticipo del piano con rate automatiche convive con il link delle rate
-- v4.42 (3w): anticipo in più quote (piano.antN): ogni quota convive con il link delle rate, l'ultima copre tutto l'anticipo
declare d public.documenti; imp jsonb; x public.pagamenti; q public.pagamenti_quote; y public.incassi;
        tok text; chiusa text := null; chi text := coalesce(auth.jwt() ->> 'email', ''); v_anticipo boolean := false;
        q0 int; an int; acc bigint;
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
  -- anticipo del piano con rate automatiche: quote da piano.quota a piano.quota + antN - 1 (antN assente = una quota, come la 3e)
  if found and x.stato <> 'annullato' and coalesce(x.piano->>'modello', '') = 'abbonamento' and coalesce((x.piano->>'accontoC')::bigint, 0) > 0 then
    q0 := coalesce((x.piano->>'quota')::int, 0);
    an := greatest(1, least(6, coalesce((x.piano->>'antN')::int, 1)));
    acc := (x.piano->>'accontoC')::bigint;
    if p_quota between q0 and q0 + an - 1 then
      if p_coperto_c > acc or (p_quota = q0 + an - 1 and p_coperto_c <> acc) then raise exception 'anticipo non coerente con il link delle rate'; end if;
      v_anticipo := true;
    end if;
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

-- 6) avvisi dei documenti firmati, accettati o rifiutati: li vede anche chi era collegato ---------------------
create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  /* (3q) · (3w): firmato, accettato e rifiutato anche per chi era collegato quando è successo */
  select (n.autore is distinct from auth.uid() or n.tipo in ('firmato', 'accettato', 'rifiutato')) and case
    when n.tipo in ('menzione', 'commento', 'richiesta', 'richiesta_fatta') then coalesce(n.per = auth.uid(), false) and public.is_staff()
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    when n.tipo = 'sospensione' then public.is_admin() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;

-- 7) versione ---------------------------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3w) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3w')
$$;

-- 8) permessi -----------------------------------------------------------------------------------------------
revoke all on function public.pagamento_spa_quota_prepara(text, integer, text, date, bigint, bigint, bigint) from public, anon;
grant execute on function public.pagamento_spa_quota_prepara(text, integer, text, date, bigint, bigint, bigint) to authenticated;
revoke all on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) from public, anon;
grant execute on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) to authenticated;
revoke all on function public.pagamento_quota_incassa(text, integer, bigint, date, text, text) from public, anon, authenticated;
grant execute on function public.pagamento_quota_incassa(text, integer, bigint, date, text, text) to service_role;
revoke all on function public.pagamento_quota_link(text, text) from public;
grant execute on function public.pagamento_quota_link(text, text) to anon, authenticated;
revoke all on function public.lp_db_versione() from public, anon;
grant execute on function public.lp_db_versione() to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  (select (public.lp_db_versione() ->> 'patch')) = '3w'                                                                    as versione,
  pg_get_constraintdef((select oid from pg_constraint where conname = 'pagamenti_quote_ck')) like '%900%'                  as quote_servizi,
  has_function_privilege('authenticated', 'public.pagamento_spa_quota_prepara(text, integer, text, date, bigint, bigint, bigint)', 'execute')
    and not has_function_privilege('anon', 'public.pagamento_spa_quota_prepara(text, integer, text, date, bigint, bigint, bigint)', 'execute') as link_servizi,
  pg_get_functiondef('public.pagamento_quota_incassa(text, integer, bigint, date, text, text)'::regprocedure) like '%(3w)%'
    and not has_function_privilege('authenticated', 'public.pagamento_quota_incassa(text, integer, bigint, date, text, text)', 'execute') as incassa_3w,
  pg_get_functiondef('public.pagamento_quota_link(text, text)'::regprocedure) like '%(3w)%'                                 as link_cliente_3w,
  pg_get_functiondef('public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)'::regprocedure) like '%(3w)%' as prepara_3w,
  pg_get_functiondef('public._notifica_vede(public.notifiche)'::regprocedure) like '%(3w)%'                                 as avvisi_firma_3w,
  (select count(*) from backup.funzioni_20261218_3w) = 5                                                                    as copia_5_funzioni;
