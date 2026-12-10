-- Copia Commissioni · patch 2z (v4.17.0 · Richiesta di pagamento diretta) · 10/12/2026
--
-- Un terzo tipo di documento, 'pagamento' (richiesta di pagamento senza preventivo né ordine):
--   bozza → inviato (numero PG-AAAA-NNNN assegnato all'invio, contenuto sigillato con l'impronta)
--         → annullato (solo con pg_annulla, se il pagamento non è avviato).
--   Lo stato del pagamento resta in public.pagamenti / public.incassi come per gli ordini.
--   Solo il team Lotus Pecas crea richieste di pagamento (vendita diretta, come i link Stripe).
--
-- 1) documenti: tipo 'pagamento' e i suoi stati (vincoli documenti_tipo_ck, documenti_stato_ck).
-- 2) numerazione: serie PG nel contatore atomico della 2x (_prossimo), next_numero_pg() solo per il team.
-- 3) guard_locked e documenti_ins_guard: numero PG- coerente, richiesta inviata immutabile, invio solo
--    con numero e impronta, annullamento solo dalla funzione dedicata; resto identico alla 2x.
-- 4) pagamento_prepara: accetta anche una richiesta di pagamento inviata (ordini: emesso o firmato
--    come prima); un preventivo non si paga mai. Resto identico alla 2o.
-- 5) pg_annulla(id, motivo): bozza o inviata, se il pagamento non è avviato né incassato; chiude il
--    pagamento preparato (stato 'annullato': il link Stripe risponde "già chiuso").
-- 6) create_share: niente link con PIN per le richieste di pagamento. log_doc_event: azione pg_inviato.
-- 7) _conservazione: richieste annullate dopo 24 mesi, come ordini annullati e preventivi chiusi.
--
-- Sicurezza: prima di sostituire le funzioni controlla che quelle in produzione siano esattamente le
-- versioni 2x/2o del repository (md5 del testo); se no si ferma senza cambiare niente.
-- Idempotente: si può rieseguire. Backup: backup.funzioni_20261210_2z.
-- Ritorno indietro: sql/supabase_patch2z_indietro.sql (solo finché non esistono richieste di pagamento).

begin;

-- 0) controllo delle funzioni da sostituire ---------------------------------------------------------
do $chk$
declare r record; v_src text;
begin
  for r in select * from (values
      ('guard_locked',        'f2eab073b134691e8a63383991e46881'),
      ('documenti_ins_guard', 'bba2b0feb2d16929997d4115039b8d27'),
      ('_prossimo',           'f06b2cda20b60cc26b2e686480d3421c'),
      ('_conservazione',      '018a5612002148cc5e0fc66a2d108920'),
      ('log_doc_event',       '09b3f189600b85c469756bbb70d243e4'),
      ('create_share',        '66ec4a4502029182fcff4a3522600543'),
      ('pagamento_prepara',   'f928b3aab9ad4e9ac7630d92e076b548')) v(nome, atteso)
  loop
    select p.prosrc into v_src from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = r.nome;
    if v_src is null then raise exception 'Patch 2z: funzione public.% assente. Niente modificato.', r.nome; end if;
    if md5(v_src) <> r.atteso and position('v4.17 (2z)' in v_src) = 0 then
      raise exception 'Patch 2z: public.% diversa dalla versione attesa (2x/2o). Niente modificato: avvisa Claude.', r.nome;
    end if;
  end loop;
end
$chk$;

-- backup delle funzioni (solo la prima volta) ------------------------------------------------------
create schema if not exists backup;
create table if not exists backup.funzioni_20261210_2z as
  select now() as salvato_il, p.proname as nome, pg_get_function_identity_arguments(p.oid) as argomenti,
         pg_get_functiondef(p.oid) as definizione
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('guard_locked', 'documenti_ins_guard', '_prossimo', '_conservazione', 'log_doc_event', 'create_share', 'pagamento_prepara');
revoke all on backup.funzioni_20261210_2z from public, anon, authenticated;

-- 1) tipo e stati ------------------------------------------------------------------------------------
alter table public.documenti drop constraint if exists documenti_tipo_ck;
alter table public.documenti add constraint documenti_tipo_ck check (tipo in ('preventivo', 'ordine', 'pagamento'));
alter table public.documenti drop constraint if exists documenti_stato_ck;
alter table public.documenti add constraint documenti_stato_ck check (
     (tipo = 'ordine' and status in ('bozza', 'emesso', 'firmato', 'annullato'))
  or (tipo = 'preventivo' and status in ('bozza', 'inviato', 'accettato', 'rifiutato', 'scaduto'))
  or (tipo = 'pagamento' and status in ('bozza', 'inviato', 'annullato')));
comment on column public.documenti.tipo is 'v4.15: preventivo | ordine · v4.17: pagamento (richiesta di pagamento diretta, PG-)';

-- 2) numerazione -------------------------------------------------------------------------------------
create or replace function public._prossimo(p_serie text) returns text
language plpgsql security definer set search_path = public as $$
declare y int := extract(year from (now() at time zone 'Europe/Rome'))::int; n int;
begin
  /* v4.17 (2z): serie PG per le richieste di pagamento */
  if p_serie not in ('LP', 'PV', 'PG') then raise exception 'serie non valida'; end if;
  insert into public.numeratori as k (serie, anno, ultimo) values (p_serie, y, public._max_numero(p_serie, y) + 1)
  on conflict (serie, anno) do update set ultimo = greatest(k.ultimo, public._max_numero(p_serie, y)) + 1
  returning k.ultimo into n;
  return p_serie || '-' || y || '-' || lpad(n::text, 4, '0');
end $$;

create or replace function public.next_numero_pg() returns text
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'Richieste di pagamento: solo il team Lotus Pecas'; end if;
  return public._prossimo('PG');
end $$;

-- 3) guardie -----------------------------------------------------------------------------------------
create or replace function public.guard_locked() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  mig boolean := coalesce(current_setting('lp.migrazione', true), '') = '2x';
  esito boolean := coalesce(current_setting('lp.esito', true), '') = '1';
begin
  /* v4.17 (2z): richieste di pagamento (tipo 'pagamento', numero PG-) */
  -- v4.15: tipo fisso e numero coerente con la serie
  if new.tipo is distinct from old.tipo and not mig then
    raise exception 'Il tipo del documento non si può cambiare';
  end if;
  if new.tipo = 'preventivo' and coalesce(new.numero, '') <> '' and new.numero !~ '^PV-' then
    raise exception 'Numero non valido per un preventivo';
  end if;
  if new.tipo = 'ordine' and coalesce(new.numero, '') ~ '^(PV|PG)-' then
    raise exception 'Numero non valido per un ordine';
  end if;
  if new.tipo = 'pagamento' and coalesce(new.numero, '') <> '' and new.numero !~ '^PG-' then
    raise exception 'Numero non valido per una richiesta di pagamento';
  end if;
  -- ritorno in bozza: il link di firma si chiude (invariato)
  if new.status = 'bozza' and old.status <> 'bozza' then delete from public.doc_shares where doc_id = new.id; end if;
  -- ordini emessi e firmati (invariato)
  if old.status in ('emesso', 'firmato') and new.status in ('emesso', 'firmato') then
    if (new.payload - 'sign' - 'meta') is distinct from (old.payload - 'sign' - 'meta') or new.hash is distinct from old.hash then
      raise exception 'Documento emesso: il contenuto non può essere modificato';
    end if;
  end if;
  if old.status = 'firmato' and new.status <> 'firmato' then
    raise exception 'Documento firmato dal cliente: crea una revisione';
  end if;
  -- annullamento: ordine in bozza (v4.15) o richiesta di pagamento in bozza o inviata (v4.17), solo dalle funzioni
  if new.status = 'annullato' and old.status <> 'annullato'
     and (not esito or not (old.status = 'bozza' or (old.tipo = 'pagamento' and old.status = 'inviato'))) then
    raise exception 'Si annulla solo con la funzione dedicata: ordine in bozza o richiesta di pagamento non pagata';
  end if;
  if old.status = 'annullato' and (new.status <> 'annullato' or (new.payload - 'meta') is distinct from (old.payload - 'meta')) then
    raise exception 'Documento annullato: non si può modificare';
  end if;
  -- v4.15: preventivi
  if old.tipo = 'preventivo' and old.status <> 'bozza'
     and ((new.payload - 'meta') is distinct from (old.payload - 'meta') or new.hash is distinct from old.hash) then
    raise exception 'Preventivo inviato: il contenuto non può essere modificato, crea una nuova revisione';
  end if;
  if new.tipo = 'preventivo' and new.status is distinct from old.status then
    if old.status in ('accettato', 'rifiutato') then raise exception 'Preventivo chiuso: crea una nuova revisione'; end if;
    if new.status in ('accettato', 'rifiutato') and not esito then
      raise exception 'Accettazione e rifiuto passano dalle funzioni dedicate';
    end if;
    if new.status = 'bozza' then raise exception 'Preventivo inviato: crea una nuova revisione'; end if;
  end if;
  -- v4.17: richieste di pagamento
  if old.tipo = 'pagamento' and old.status <> 'bozza'
     and ((new.payload - 'meta') is distinct from (old.payload - 'meta') or new.hash is distinct from old.hash
          or new.numero is distinct from old.numero) then
    raise exception 'Richiesta di pagamento inviata: il contenuto non può essere modificato';
  end if;
  if new.tipo = 'pagamento' and new.status is distinct from old.status then
    if new.status = 'bozza' then raise exception 'Richiesta di pagamento inviata: non torna in bozza'; end if;
    if new.status = 'inviato' and (coalesce(new.numero, '') !~ '^PG-' or coalesce(new.hash, '') = '') then
      raise exception 'Richiesta di pagamento: si invia con numero PG e impronta';
    end if;
  end if;
  -- v4.15: accettazione, rifiuto e collegamenti solo dalle funzioni dedicate
  if not esito and not mig and
     row(new.accettato_at, new.accettato_da, new.accettato_per, new.accettato_come, new.accettato_hash, new.accettato_ip,
         new.accettato_ua, new.accettato_prova, new.rifiutato_at, new.rifiutato_da, new.rifiutato_come, new.rifiuto_motivo,
         new.preventivo_id, new.ordine_id)
     is distinct from
     row(old.accettato_at, old.accettato_da, old.accettato_per, old.accettato_come, old.accettato_hash, old.accettato_ip,
         old.accettato_ua, old.accettato_prova, old.rifiutato_at, old.rifiutato_da, old.rifiutato_come, old.rifiuto_motivo,
         old.preventivo_id, old.ordine_id) then
    raise exception 'Dati di accettazione e collegamenti modificabili solo dalle funzioni dedicate';
  end if;
  return new;
end $$;

create or replace function public.documenti_ins_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  /* v4.17 (2z): richieste di pagamento solo dal team, numero PG-, invio con numero e impronta */
  if coalesce(current_setting('lp.esito', true), '') = '1' then return new; end if;
  if exists (select 1 from public.documenti d where d.id = new.id) then return new; end if;
  if new.status in ('accettato', 'rifiutato', 'scaduto', 'annullato') then
    raise exception 'Stato non ammesso per un documento nuovo';
  end if;
  if new.accettato_at is not null or new.rifiutato_at is not null or new.preventivo_id is not null or new.ordine_id is not null
     or new.accettato_come is not null or new.accettato_hash is not null then
    raise exception 'Dati di accettazione e collegamenti modificabili solo dalle funzioni dedicate';
  end if;
  if new.tipo = 'preventivo' and coalesce(new.numero, '') <> '' and new.numero !~ '^PV-' then
    raise exception 'Numero non valido per un preventivo';
  end if;
  if new.tipo = 'ordine' and coalesce(new.numero, '') ~ '^(PV|PG)-' then
    raise exception 'Numero non valido per un ordine';
  end if;
  if new.tipo = 'pagamento' then
    if not public.is_team() and auth.uid() is not null then
      raise exception 'Richieste di pagamento: solo il team Lotus Pecas';
    end if;
    if coalesce(new.numero, '') <> '' and new.numero !~ '^PG-' then
      raise exception 'Numero non valido per una richiesta di pagamento';
    end if;
    if new.status = 'inviato' and (coalesce(new.numero, '') !~ '^PG-' or coalesce(new.hash, '') = '') then
      raise exception 'Richiesta di pagamento: si invia con numero PG e impronta';
    end if;
  end if;
  return new;
end $$;

-- 4) pagamento_prepara: come la 2o, più le richieste di pagamento inviate -----------------------------
create or replace function public.pagamento_prepara(p_doc text, p_piano jsonb)
returns text language plpgsql security definer set search_path to 'public','extensions' as $function$
declare d public.documenti; imp jsonb; x public.pagamenti; tok text;
        v_imp bigint; v_tot bigint; v_una bigint; v_somma bigint; r jsonb; n int := 0; intv text := null; per int := null;
begin
  /* v4.17 (2z): anche richieste di pagamento inviate; mai i preventivi */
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
                       'modalita', coalesce(d.payload->'pay'->>'mode','classica'), 'stato_doc', d.status, 'tipo', d.tipo));
  return tok;
end $function$;

-- 5) annullamento della richiesta di pagamento --------------------------------------------------------
create or replace function public.pg_annulla(p_id text, p_motivo text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.documenti; x public.pagamenti; em text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'Richieste di pagamento: solo il team Lotus Pecas'; end if;
  select * into d from public.documenti where id = p_id for update;
  if not found then raise exception 'documento non trovato'; end if;
  if d.tipo <> 'pagamento' or d.status not in ('bozza', 'inviato') then
    raise exception 'Si annulla solo una richiesta di pagamento in bozza o inviata';
  end if;
  select * into x from public.pagamenti where doc_id = p_id for update;
  if found and (x.stato in ('in_elaborazione', 'pagato', 'rimborsato', 'contestato') or coalesce(x.incassato_c, 0) > 0) then
    raise exception 'Pagamento già avviato o incassato: la richiesta non si può annullare';
  end if;
  if exists (select 1 from public.incassi i where i.doc_id = p_id and (i.stato in ('parziale', 'incassato') or coalesce(i.incassato_c, 0) > 0)) then
    raise exception 'Incasso già registrato: la richiesta non si può annullare';
  end if;
  perform set_config('lp.esito', '1', true);
  update public.documenti set status = 'annullato', updated_at = now(),
         payload = jsonb_set(coalesce(payload, '{}'::jsonb), '{meta}',
           (case when jsonb_typeof(payload -> 'meta') = 'object' then payload -> 'meta' else '{}'::jsonb end)
           || jsonb_build_object('annullato', jsonb_build_object('at', now(), 'da', em, 'motivo', left(coalesce(p_motivo, ''), 1000))), true)
   where id = p_id;
  -- il link di pagamento risponde "già chiuso"; l'app chiede poi a lp-pagamenti di far scadere la sessione aperta
  update public.pagamenti set stato = 'annullato', updated_at = now() where doc_id = p_id;
  perform public._doc_event(p_id, 'pg_annullata', 'app', '', em, jsonb_build_object('motivo', left(coalesce(p_motivo, ''), 1000), 'stato_prima', d.status));
  return jsonb_build_object('ok', true, 'status', 'annullato', 'sessione', coalesce(x.sessione, ''));
end $$;

-- 6) link con PIN e azioni registrabili ---------------------------------------------------------------
create or replace function public.create_share(p_id text, p_token text, p_pin text, p_days integer)
returns timestamp with time zone language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare d public.documenti; exp timestamptz;
begin
  /* v4.17 (2z): niente link con PIN per le richieste di pagamento */
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id;
  if not found then raise exception 'documento non trovato'; end if;
  if not (d.owner = auth.uid() or public.is_team()) then raise exception 'non autorizzato'; end if;
  if d.tipo = 'preventivo' then raise exception 'Il preventivo si condivide con il link senza PIN'; end if;
  if d.tipo = 'pagamento' then raise exception 'La richiesta di pagamento si invia con il link di pagamento'; end if;
  if d.status not in ('bozza', 'emesso', 'firmato') then raise exception 'stato non condivisibile'; end if;
  if length(p_token) < 40 then raise exception 'token non valido'; end if;
  if p_pin !~ '^\d{6}$' then raise exception 'PIN non valido'; end if;
  exp := now() + make_interval(days => greatest(1, least(coalesce(p_days, 30), 365)));
  insert into public.doc_shares (doc_id, token, pin_hash, expires, attempts, created_by)
  values (p_id, p_token, extensions.crypt(p_pin, extensions.gen_salt('bf')), exp, 0, auth.uid())
  on conflict (doc_id) do update set token = excluded.token, pin_hash = excluded.pin_hash,
    expires = excluded.expires, attempts = 0, created_by = excluded.created_by, created_at = now();
  perform public._doc_event(p_id, 'link_creato', 'link+pin', '', coalesce(auth.jwt() ->> 'email', ''),
    jsonb_build_object('scade', exp, 'stato', d.status));
  return exp;
end $$;

create or replace function public.log_doc_event(p_id text, p_action text, p_channel text default ''::text,
  p_to text default ''::text, p_detail jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  /* v4.17 (2z): azione pg_inviato */
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not exists (select 1 from public.documenti d where d.id = p_id
                  and (d.owner = auth.uid() or public.is_team() or public.is_member(d.id))) then
    raise exception 'non autorizzato';
  end if;
  if p_action not in ('email', 'email_eml', 'condivisione', 'pdf', 'link_copiato', 'pin_copiato', 'documento',
                      'firma_cartacea', 'emesso', 'prev_inviato', 'pg_inviato') then
    raise exception 'azione non ammessa';
  end if;
  perform public._doc_event(p_id, p_action, p_channel, p_to, coalesce(auth.jwt() ->> 'email', ''), p_detail);
end $$;

-- 7) conservazione ----------------------------------------------------------------------------------
create or replace function public._conservazione() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare r jsonb; nu int; na int;
begin
  /* v4.17 (2z): richieste di pagamento annullate dopo 24 mesi */
  with del as (
    delete from public.documenti d
     where ((d.status = 'bozza' and d.updated_at < now() - interval '12 months')
         or (d.status = 'emesso' and d.updated_at < now() - interval '24 months')
         or (d.tipo = 'preventivo' and d.status in ('rifiutato', 'scaduto') and d.updated_at < now() - interval '24 months')
         or (d.tipo in ('ordine', 'pagamento') and d.status = 'annullato' and d.updated_at < now() - interval '24 months'))
       -- un pagamento preparato blocca la cancellazione, salvo quello chiuso con la richiesta annullata
       and not exists (select 1 from public.pagamenti x where x.doc_id = d.id
                        and not (d.tipo = 'pagamento' and d.status = 'annullato' and x.stato = 'annullato'))
       and not exists (select 1 from public.incassi x where x.doc_id = d.id)
       and not exists (select 1 from public.fatture x where x.doc_id = d.id)
    returning d.id, d.numero, d.status, d.tipo),
  ev as (delete from public.doc_events e using del where e.doc_id = del.id returning e.id)
  select jsonb_build_object(
           'bozze', count(*) filter (where status = 'bozza'),
           'emessi', count(*) filter (where status = 'emesso'),
           'preventivi', count(*) filter (where tipo = 'preventivo' and status in ('rifiutato', 'scaduto')),
           'annullati', count(*) filter (where status = 'annullato'),
           'numeri', coalesce(jsonb_agg(coalesce(numero, id)), '[]'::jsonb),
           'eventi', (select count(*) from ev))
    into r from del;
  delete from public.utenti_eventi where at < now() - interval '12 months';
  get diagnostics nu = row_count;
  delete from public.audit_log where at < now() - interval '24 months';
  get diagnostics na = row_count;
  r := r || jsonb_build_object('registro_utenti', nu, 'audit_log', na);
  insert into public.audit_log (tabella, operazione, ruolo, dopo) values ('conservazione', 'pulizia', session_user::text, r);
  return r;
end $$;

-- 8) permessi ---------------------------------------------------------------------------------------
revoke all on function public._prossimo(text), public.guard_locked(), public.documenti_ins_guard(), public._conservazione()
  from public, anon, authenticated;
revoke all on function public.next_numero_pg(), public.pg_annulla(text, text) from public, anon;
grant execute on function public.next_numero_pg(), public.pg_annulla(text, text) to authenticated;
revoke execute on function public.pagamento_prepara(text, jsonb) from public, anon;
grant execute on function public.pagamento_prepara(text, jsonb) to authenticated;
revoke all on function public.create_share(text, text, text, integer), public.log_doc_event(text, text, text, text, jsonb) from public, anon;
grant execute on function public.create_share(text, text, text, integer), public.log_doc_event(text, text, text, text, jsonb) to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  pg_get_constraintdef((select oid from pg_constraint where conname = 'documenti_tipo_ck')) like '%pagamento%'         as tipo_pagamento,
  pg_get_constraintdef((select oid from pg_constraint where conname = 'documenti_stato_ck')) like '%''pagamento''%'   as stati_pagamento,
  to_regprocedure('public.next_numero_pg()') is not null                                                             as numero_pg,
  to_regprocedure('public.pg_annulla(text, text)') is not null                                                       as annulla_pg,
  not has_function_privilege('anon', 'public.next_numero_pg()', 'execute')                                           as numero_pg_chiuso_anon,
  not has_function_privilege('anon', 'public.pg_annulla(text, text)', 'execute')                                     as annulla_chiuso_anon,
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
     and p.proname in ('guard_locked', 'documenti_ins_guard', '_prossimo', '_conservazione', 'log_doc_event', 'create_share', 'pagamento_prepara')
     and position('v4.17 (2z)' in p.prosrc) > 0) = 7                                                                 as funzioni_2z,
  (select count(*) from backup.funzioni_20261210_2z) = 7                                                             as backup_7;
