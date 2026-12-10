-- Copia Commissioni · patch 3a (v4.18.0 · Rate, avvisi e ricevute) · 10/12/2026
--
-- Cambiano due funzioni.
-- A) public.incasso_sollecito, che registra ogni messaggio inviato al cliente nella cronologia del
--    documento (public.incassi.solleciti).
--   1) Ogni messaggio può indicare la rata a cui si riferisce:
--        p_quota  indice della rata nel piano del documento (0 = prima voce: anticipo, primo pagamento…)
--        p_rata   etichetta leggibile, es. "Rata 3 di 12 · 10/01/2027"
--      Senza rata (chiamate della v4.17 e precedenti) il messaggio resta riferito al documento.
--   2) Due nuovi scopi oltre a link, promemoria e sollecito:
--        avviso   = avviso di scadenza, prima che la rata scada
--        ricevuta = conferma di pagamento ricevuto (ricevuta in PDF)
--   3) Cronologia fino a 200 messaggi per documento (prima 50): un noleggio di 48 canoni con avviso e
--      ricevuta per ogni canone supera i 50.
-- Le chiamate esistenti (4 argomenti, con nome) continuano a funzionare senza modifiche.
-- B) public.pagamento_registra (pagamento ricevuto fuori da Stripe, patch 2s):
--   1) vale anche per le richieste di pagamento dirette inviate (PG-): nella v4.17 la voce "Pagato fuori
--      da Stripe…" di una richiesta rispondeva "documento non firmato";
--   2) storico degli estremi dei pagamenti fino a 200 (prima 50): una rata registrata per volta.
--   Tutto il resto identico alla 2s.
--
-- Sicurezza: prima di sostituire le funzioni controlla che quelle in produzione siano esattamente le
-- versioni delle patch 2p e 2s (md5 del testo); se no si ferma senza cambiare niente.
-- Idempotente: si può rieseguire. Backup: backup.funzioni_20261210_3a.
-- Ritorno indietro: sql/supabase_patch3a_indietro.sql (messaggi e pagamenti già registrati restano).

begin;

-- 0) controllo della funzione da sostituire --------------------------------------------------------
do $chk$
declare v_src text;
begin
  if to_regclass('public.incassi') is null then raise exception 'Patch 3a: tabella public.incassi assente (patch 2n). Niente modificato.'; end if;
  select p.prosrc into v_src from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'incasso_sollecito'
   order by p.pronargs limit 1;
  if v_src is null then raise exception 'Patch 3a: funzione public.incasso_sollecito assente. Niente modificato.'; end if;
  if md5(v_src) <> '84eb9d8220e1568538991b2b164f0b68' and position('v4.18 (3a)' in v_src) = 0 then
    raise exception 'Patch 3a: public.incasso_sollecito diversa dalla versione attesa (2p). Niente modificato: avvisa Claude.';
  end if;
  v_src := null;
  select p.prosrc into v_src from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'pagamento_registra';
  if v_src is null then raise exception 'Patch 3a: funzione public.pagamento_registra assente (patch 2s). Niente modificato.'; end if;
  if md5(v_src) <> '5e2e734ec4c1183038a24963f137df5f' and position('v4.18 (3a)' in v_src) = 0 then
    raise exception 'Patch 3a: public.pagamento_registra diversa dalla versione attesa (2s). Niente modificato: avvisa Claude.';
  end if;
end
$chk$;

-- backup delle funzioni (solo la prima volta) ------------------------------------------------------
create schema if not exists backup;
create table if not exists backup.funzioni_20261210_3a as
  select now() as salvato_il, p.proname::text as nome, pg_get_function_identity_arguments(p.oid) as argomenti,
         pg_get_functiondef(p.oid) as definizione
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname in ('incasso_sollecito', 'pagamento_registra')
     and position('v4.18 (3a)' in p.prosrc) = 0;
revoke all on backup.funzioni_20261210_3a from public, anon, authenticated;

-- 1) messaggi: due argomenti facoltativi in più (rata) e due scopi nuovi ----------------------------
drop function if exists public.incasso_sollecito(text, text, text, text);
create or replace function public.incasso_sollecito(p_doc text, p_canale text, p_a text, p_tipo text default 'sollecito',
                                                     p_quota integer default null, p_rata text default null)
returns jsonb language plpgsql security invoker set search_path to 'public' as $function$
-- v4.18 (3a): messaggio riferito a una rata (p_quota, p_rata), scopi avviso e ricevuta, cronologia di 200
declare s jsonb; r public.incassi; t text := coalesce(nullif(p_tipo, ''), 'sollecito');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if p_canale not in ('whatsapp','email','altro') then raise exception 'canale non valido'; end if;
  if t not in ('sollecito','link','promemoria','avviso','ricevuta') then raise exception 'tipo di messaggio non valido'; end if;
  if p_quota is not null and (p_quota < 0 or p_quota > 999) then raise exception 'rata non valida'; end if;
  s := jsonb_build_object('at', now(), 'canale', p_canale, 'tipo', t, 'a', left(coalesce(p_a,''), 120),
                          'da', coalesce(auth.jwt() ->> 'email',''));
  if p_quota is not null then
    s := s || jsonb_build_object('quota', p_quota, 'rata', left(coalesce(p_rata,''), 80));
  end if;
  insert into public.incassi(doc_id, solleciti) values (p_doc, jsonb_build_array(s))
  on conflict (doc_id) do update set solleciti = jsonb_path_query_array(jsonb_build_array(s) || incassi.solleciti, '$[0 to 199]')
  returning * into r;
  if r.doc_id is null then raise exception 'documento non accessibile'; end if;
  return to_jsonb(r);
end $function$;

-- 2) pagamento ricevuto fuori da Stripe: anche le richieste di pagamento inviate ------------------------
create or replace function public.pagamento_registra(p_doc text, p_data date, p_importo_c bigint, p_metodo text,
                                                     p_riferimento text, p_note text, p_totale_c bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
-- v4.18 (3a): anche le richieste di pagamento inviate (PG-); storico degli estremi fino a 200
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
  select * into x from public.pagamenti where doc_id = p_doc;
  if found and x.stato <> 'annullato' then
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

-- 3) permessi: come prima, solo utenti autenticati ---------------------------------------------------
revoke all on function public.incasso_sollecito(text, text, text, text, integer, text) from public, anon;
grant execute on function public.incasso_sollecito(text, text, text, text, integer, text) to authenticated;
revoke all on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) from public, anon;
grant execute on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  to_regprocedure('public.incasso_sollecito(text, text, text, text, integer, text)') is not null            as funzione_3a,
  to_regprocedure('public.incasso_sollecito(text, text, text, text)') is null                               as vecchia_rimossa,
  not has_function_privilege('anon', 'public.incasso_sollecito(text, text, text, text, integer, text)', 'execute') as chiusa_anon,
  has_function_privilege('authenticated', 'public.incasso_sollecito(text, text, text, text, integer, text)', 'execute') as aperta_utenti,
  position('v4.18 (3a)' in (select prosrc from pg_proc where proname = 'pagamento_registra')) > 0            as registra_3a,
  not has_function_privilege('anon', 'public.pagamento_registra(text, date, bigint, text, text, text, bigint)', 'execute') as registra_chiusa_anon,
  (select count(*) from backup.funzioni_20261210_3a) = 2                                                     as backup_2;
