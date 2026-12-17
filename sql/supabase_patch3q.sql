-- =====================================================================
-- Copia Commissioni · patch 3q · Commenti e richieste sui documenti, storico delle azioni, contabile sostituibile
-- (app v4.40) · 17/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3q_indietro.sql
--
-- Perché (decisioni del 17/12/2026):
--   - Dal documento (preventivo, ordine, richiesta di pagamento) si chiedono chiarimenti o azioni ai colleghi taggandoli con @.
--     Conversazioni solo del team. Un tecnico taggato (o destinatario di una richiesta) vede la sola conversazione,
--     con numero e cliente del documento: non il documento né i prezzi.
--   - Richiesta = commento con un destinatario e uno stato (aperta → fatta). Più richieste per documento.
--     La segna «fatta» (o la riapre) il destinatario oppure chi l'ha aperta.
--   - Storico «chi ha fatto cosa e quando» registrato dal database: creazione, salvataggi con le sezioni cambiate
--     (raggruppati ogni 10 minuti per persona), cambi di stato, messaggi e cambi di stato degli incassi, contabili,
--     commenti e richieste. Si vede da chi vede il documento; commenti, richieste e contabili solo dal team.
--   - Contabile sostituibile: la vecchia resta (nel bucket e nel documento, segnata come sostituita). Solo il team
--     cambia le contabili: se le tocca un altro utente, il database rimette quelle di prima.
--
-- Cosa cambia:
--   1) team_commenti: ambito «documento»; colonne della richiesta (destinatario, stato, chiusura).
--   2) _team_elemento, _team_elemento_titolo, _team_thread_vede: il documento come elemento delle conversazioni.
--   3) _team_commento_json, team_commento_salva, team_commento_elimina: richieste, avvisi «richiesta», storico.
--   4) team_richiesta_stato, team_richieste (scheda Richieste della campanella), doc_commenti_conteggi (icone negli elenchi).
--   5) _notifica_vede: avvisi «richiesta» e «richiesta_fatta» solo al destinatario.
--   6) Trigger sullo storico: documenti (creazione, salvataggi, stati, contabili, eliminazione) e incassi (messaggi, stato).
--      Un errore nello storico non blocca mai il salvataggio: diventa un avviso nel log del database.
--   7) list_doc_events: per chi non è del team niente commenti, richieste e contabili.
--   8) lp_db_versione: 3q.
--   Copia delle funzioni sostituite in backup.funzioni_20261217_3q.
-- Niente cambia per documenti, impronte, pagamenti, report e avvisi già salvati.
-- Si ferma se manca la patch 3p: niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
begin
  if to_regprocedure('public.lp_db_versione()') is null or to_regclass('public.team_commenti') is null then raise exception 'Patch 3q: serve la patch 3p. Niente modificato.'; end if;
  if to_regclass('public.doc_events') is null or to_regprocedure('public._doc_event(text, text, text, text, text, jsonb)') is null then raise exception 'Patch 3q: storico (doc_events) assente. Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261217_3q (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261217_3q enable row level security;
insert into backup.funzioni_20261217_3q (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid in ('public._team_elemento(text, text)'::regprocedure, 'public._team_elemento_titolo(text, text)'::regprocedure,
                 'public._team_thread_vede(text, text, uuid)'::regprocedure, 'public._team_commento_json(public.team_commenti)'::regprocedure,
                 'public.team_commento_salva(jsonb)'::regprocedure, 'public.team_commento_elimina(uuid)'::regprocedure,
                 'public._notifica_vede(public.notifiche)'::regprocedure, 'public.list_doc_events(text)'::regprocedure,
                 'public.lp_db_versione()'::regprocedure)
on conflict (nome) do nothing;

-- 1) conversazioni sui documenti e richieste ----------------------------------------------------------
alter table public.team_commenti drop constraint if exists team_commenti_ambito_check;
alter table public.team_commenti add constraint team_commenti_ambito_check check (ambito in ('report','nota','segnalazione','documento'));
alter table public.team_commenti add column if not exists richiesta_per uuid;
alter table public.team_commenti add column if not exists richiesta_stato text;
alter table public.team_commenti add column if not exists richiesta_chiusa_il timestamptz;
alter table public.team_commenti add column if not exists richiesta_chiusa_da uuid;
alter table public.team_commenti drop constraint if exists team_commenti_richiesta_check;
alter table public.team_commenti add constraint team_commenti_richiesta_check
  check ((richiesta_per is null and richiesta_stato is null) or (richiesta_per is not null and richiesta_stato in ('aperta','fatta')));
create index if not exists team_commenti_richieste on public.team_commenti (richiesta_per, richiesta_stato) where richiesta_per is not null;

-- 2) il documento come elemento delle conversazioni -----------------------------------------------------
create or replace function public._team_elemento(p_ambito text, p_rif text) returns uuid
language plpgsql stable security definer set search_path = public as $$
/* (3q) anche il documento: restituisce chi lo ha creato (o un id vuoto se manca) */
declare r public.team_report; v_cap text; o uuid; d public.documenti;
begin
  if p_ambito = 'report' then
    if coalesce(p_rif, '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[a-z0-9]{4,16}$' then return null; end if;
    select * into r from public.team_report where id = split_part(p_rif, ':', 1)::uuid; if r.id is null then return null; end if;
    v_cap := split_part(p_rif, ':', 2);
    if exists (select 1 from jsonb_each(r.giorni) g, jsonb_array_elements(coalesce(g.value -> 'cap', '[]'::jsonb)) c where c.value ->> 'id' = v_cap)
       or exists (select 1 from jsonb_array_elements(coalesce(r.attivita, '[]'::jsonb)) c where c.value ->> 'id' = v_cap) then return r.user_id; end if;
    return null;
  elsif p_ambito in ('nota','segnalazione') then
    if coalesce(p_rif, '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return null; end if;
    select user_id into o from public.team_note where id = p_rif::uuid and tipo = p_ambito; return o;
  elsif p_ambito = 'documento' then
    if coalesce(p_rif, '') !~ '^[A-Za-z0-9_-]{1,80}$' then return null; end if;
    select * into d from public.documenti where id = p_rif; if d.id is null then return null; end if;
    return coalesce(d.owner, '00000000-0000-0000-0000-000000000000'::uuid);
  end if;
  return null;
end $$;

-- chi vede una conversazione: amministratori, autore dell'elemento, taggati, chi ha commentato, destinatari delle richieste;
-- sui documenti tutto il team (non i tecnici, che vedono solo quelle in cui sono taggati o destinatari)
create or replace function public._team_thread_vede(p_ambito text, p_rif text, p_owner uuid) returns boolean
language sql stable security definer set search_path = public as $$
  /* (3q) */
  select auth.uid() is not null and public.is_staff() and (public.is_admin() or p_owner = auth.uid()
    or (p_ambito = 'documento' and public.is_team())
    or exists (select 1 from public.menzioni m where m.utente = auth.uid()
                and ((m.ambito = p_ambito and m.rif = p_rif) or (m.ambito = 'commento' and m.extra ->> 'thread' = p_ambito || '|' || p_rif)))
    or exists (select 1 from public.team_commenti c where c.ambito = p_ambito and c.rif = p_rif and (c.autore = auth.uid() or c.richiesta_per = auth.uid())))
$$;

create or replace function public._team_elemento_titolo(p_ambito text, p_rif text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
/* (3q) documento: numero e cliente (quello che un tecnico taggato può leggere) */
declare r public.team_report; n public.team_note; e jsonb; v_cap text; d public.documenti; v_cli text;
begin
  if p_ambito = 'report' then
    select * into r from public.team_report where id = split_part(p_rif, ':', 1)::uuid; v_cap := split_part(p_rif, ':', 2);
    select c.value into e from (select c.value from jsonb_each(coalesce(r.giorni, '{}'::jsonb)) g, jsonb_array_elements(coalesce(g.value -> 'cap', '[]'::jsonb)) c
                                 union all select c.value from jsonb_array_elements(coalesce(r.attivita, '[]'::jsonb)) c) c where c.value ->> 'id' = v_cap limit 1;
    return jsonb_build_object('titolo', coalesce(nullif(btrim(e ->> 't'), ''), left(coalesce(e ->> 'x', ''), 140)), 'tag', coalesce(e ->> 'k', ''), 'f', coalesce(e -> 'f', '[]'::jsonb),
                              'settimana', r.settimana);
  elsif p_ambito = 'documento' then
    select * into d from public.documenti where id = p_rif;
    v_cli := coalesce(nullif(btrim(d.payload #>> '{cli,ragione}'), ''), nullif(btrim(d.cliente), ''), '');
    return jsonb_build_object('titolo', left(concat_ws(' · ', coalesce(nullif(d.numero, ''), case d.tipo when 'preventivo' then 'Preventivo' when 'pagamento' then 'Richiesta di pagamento' else 'Ordine' end || ' in bozza'),
                                                   nullif(v_cli, '')), 200),
                              'doc', d.id, 'tipo', coalesce(d.tipo, 'ordine'), 'numero', coalesce(d.numero, ''), 'cliente', v_cli, 'f', '[]'::jsonb);
  end if;
  select * into n from public.team_note where id = p_rif::uuid;
  return jsonb_build_object('titolo', coalesce(nullif(btrim(n.titolo), ''), left(n.testo, 140)), 'f', n.allegati, 'settimana', n.settimana, 'priorita', n.priorita);
end $$;

create or replace function public._team_nome(p uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(btrim(coalesce(x.nome, '') || ' ' || coalesce(x.cognome, '')), '') from public.utenti_profilo x where x.user_id = p), '')
$$;

create or replace function public._team_commento_json(c public.team_commenti) returns jsonb
language sql stable security definer set search_path = public as $$
  /* (3q) con la richiesta */
  select jsonb_build_object('id', c.id, 'ambito', c.ambito, 'rif', c.rif, 'autore_id', c.autore, 'mio', c.autore = auth.uid(),
    'autore', public._team_nome(c.autore),
    'at', c.created_at, 'modificato', c.updated_at > c.created_at + interval '5 seconds', 'eliminato', c.eliminato_il is not null)
  || case when c.eliminato_il is null then jsonb_build_object('testo', c.testo, 'testo_h', c.testo_h, 'link', c.link, 'allegati', c.allegati) else '{}'::jsonb end
  || case when c.eliminato_il is null and c.richiesta_per is not null then jsonb_build_object('richiesta', jsonb_build_object(
       'per', c.richiesta_per, 'per_nome', public._team_nome(c.richiesta_per), 'stato', c.richiesta_stato, 'mia', c.richiesta_per = auth.uid(),
       'chiusa_il', c.richiesta_chiusa_il, 'chiusa_da', case when c.richiesta_chiusa_da is null then null else public._team_nome(c.richiesta_chiusa_da) end)) else '{}'::jsonb end
$$;

-- 3) commenti: richieste, avvisi e storico ------------------------------------------------------------------------
create or replace function public.team_commento_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3q) sui documenti: richiesta con destinatario; avviso «richiesta»; riga nello storico del documento */
declare u uuid := auth.uid(); c public.team_commenti; o uuid; v_id uuid := nullif(p ->> 'id', '')::uuid; v_amb text := coalesce(p ->> 'ambito', ''); v_rif text := coalesce(p ->> 'rif', '');
  v_link jsonb := coalesce(p -> 'link', '[]'::jsonb); v_all jsonb := coalesce(p -> 'allegati', '[]'::jsonb); x jsonb; v_ids uuid[]; v_tit jsonb; v_nome text; w uuid; nuovo boolean := v_id is null;
  v_per uuid;
begin
  perform public._team_solo();
  if v_id is not null then
    select * into c from public.team_commenti where id = v_id;
    if c.id is null or c.eliminato_il is not null then raise exception 'TEAM: commento non trovato'; end if;
    if c.autore <> u then raise exception 'TEAM: puoi modificare solo i tuoi commenti' using errcode = '42501'; end if;
    v_amb := c.ambito; v_rif := c.rif;
  end if;
  o := public._team_elemento(v_amb, v_rif); if o is null then raise exception 'TEAM: elemento non trovato (salva prima l''attività)'; end if;
  if not public._team_thread_vede(v_amb, v_rif, o) then raise exception 'TEAM: conversazione riservata' using errcode = '42501'; end if;
  if jsonb_typeof(v_link) <> 'array' or jsonb_array_length(v_link) > 10 then raise exception 'TEAM: al massimo 10 link'; end if;
  for x in select * from jsonb_array_elements(v_link) loop
    if coalesce(x ->> 'url', '') !~* '^https?://[^\s]+$' or length(x ->> 'url') > 2000 then raise exception 'TEAM: link non valido (deve iniziare con https://)'; end if;
  end loop;
  if jsonb_typeof(v_all) <> 'array' or jsonb_array_length(v_all) > 10 then raise exception 'TEAM: al massimo 10 allegati'; end if;
  for x in select * from jsonb_array_elements(v_all) loop
    if coalesce(x ->> 'path', '') not like u::text || '/%' or (x ->> 'path') like '%..%' then raise exception 'TEAM: allegato non valido'; end if;
    if coalesce((x ->> 'size')::bigint, 0) > 3145728 then raise exception 'TEAM: ogni allegato può pesare al massimo 3 MB'; end if;
  end loop;
  if btrim(coalesce(p ->> 'testo', '')) = '' and jsonb_array_length(v_link) = 0 and jsonb_array_length(v_all) = 0 then raise exception 'TEAM: scrivi il commento'; end if;
  -- richiesta (solo sui documenti e solo quando il commento nasce)
  if nuovo and coalesce(p ->> 'richiesta_per', '') <> '' then
    if v_amb <> 'documento' then raise exception 'TEAM: le richieste si fanno solo sui documenti'; end if;
    if (p ->> 'richiesta_per') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then raise exception 'TEAM: destinatario non valido'; end if;
    v_per := (p ->> 'richiesta_per')::uuid;
    if v_per = u then raise exception 'TEAM: la richiesta va a un collega, non a te'; end if;
    if not exists (select 1 from public.utenti_profilo pp where pp.user_id = v_per and pp.tipo = 'team' and not pp.sospeso) then raise exception 'TEAM: destinatario non valido'; end if;
    if (select count(*) from public.team_commenti where ambito = v_amb and rif = v_rif and richiesta_stato = 'aperta') >= 50 then raise exception 'TEAM: troppe richieste aperte su questo documento'; end if;
  end if;
  if nuovo then
    if (select count(*) from public.team_commenti where ambito = v_amb and rif = v_rif) >= 500 then raise exception 'TEAM: conversazione troppo lunga'; end if;
    insert into public.team_commenti (ambito, rif, proprietario, autore, testo, testo_h, link, allegati, richiesta_per, richiesta_stato)
    values (v_amb, v_rif, o, u, left(coalesce(p ->> 'testo', ''), 8000), public._team_html(p ->> 'testo_h'), v_link, v_all, v_per, case when v_per is not null then 'aperta' end) returning * into c;
  else
    update public.team_commenti set testo = left(coalesce(p ->> 'testo', ''), 8000), testo_h = public._team_html(p ->> 'testo_h'), link = v_link, allegati = v_all, updated_at = now()
     where id = v_id returning * into c;
  end if;
  -- menzioni nel commento: chi è taggato entra nella conversazione
  v_tit := public._team_elemento_titolo(v_amb, v_rif);
  v_ids := array(select v::uuid from jsonb_array_elements_text(case when jsonb_typeof(p -> 'm') = 'array' then p -> 'm' else '[]'::jsonb end) v
                  where v ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  perform public._menzioni_sync('commento', c.id::text, v_ids, v_tit ->> 'titolo', c.testo,
    jsonb_build_object('thread', v_amb || '|' || v_rif, 'ambito', v_amb, 'rif', v_rif, 'tag', coalesce(v_tit ->> 'tag', ''), 'settimana', v_tit ->> 'settimana',
                       'xh', c.testo_h, 'l', c.link, 'f', coalesce(v_tit -> 'f', '[]'::jsonb) || c.allegati));
  if nuovo then
    select public._team_nome(u) into v_nome;
    -- avviso «richiesta» al destinatario
    if c.richiesta_per is not null then
      insert into public.notifiche (tipo, doc_id, cliente, voce, numero, metodo, autore, per, rif, chiave)
      values ('richiesta', case when v_amb = 'documento' then v_rif end, nullif(v_nome, ''), left(coalesce(v_tit ->> 'titolo', ''), 140), v_amb || '|' || v_rif, v_amb, u, c.richiesta_per, c.id::text,
              'richiesta:' || c.id || ':' || c.richiesta_per)
      on conflict (chiave) do nothing;
    end if;
    -- avviso a chi partecipa (autore dell'elemento, chi ha commentato, chi è taggato, destinatari delle richieste)
    for w in select distinct z.x from (
        select o as x union select autore from public.team_commenti where ambito = v_amb and rif = v_rif and eliminato_il is null
        union select richiesta_per from public.team_commenti where ambito = v_amb and rif = v_rif and eliminato_il is null and richiesta_per is not null
        union select utente from public.menzioni where ambito = v_amb and rif = v_rif
        union select utente from public.menzioni where ambito = 'commento' and extra ->> 'thread' = v_amb || '|' || v_rif) z
      where z.x is not null and z.x <> u and not (z.x = any(v_ids)) and z.x is distinct from c.richiesta_per
        and exists (select 1 from public.utenti_profilo pp where pp.user_id = z.x and pp.tipo = 'team' and not pp.sospeso) loop
      insert into public.notifiche (tipo, doc_id, cliente, voce, numero, metodo, autore, per, rif, chiave)
      values ('commento', case when v_amb = 'documento' then v_rif end, nullif(v_nome, ''), left(coalesce(v_tit ->> 'titolo', ''), 140), v_amb || '|' || v_rif, v_amb, u, w, c.id::text,
              'commento:' || c.id || ':' || w)
      on conflict (chiave) do nothing;
    end loop;
    if v_amb = 'documento' then
      perform public._doc_event(v_rif, case when c.richiesta_per is not null then 'richiesta' else 'commento' end, '', '', coalesce(auth.jwt() ->> 'email', ''),
        jsonb_strip_nulls(jsonb_build_object('cid', c.id, 'per', case when c.richiesta_per is not null then public._team_nome(c.richiesta_per) end, 'testo', left(c.testo, 140))));
    end if;
  end if;
  return public._team_commento_json(c);
end $$;

create or replace function public.team_commento_elimina(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3q) anche gli avvisi delle richieste; riga nello storico del documento */
declare c public.team_commenti; v_all jsonb;
begin
  perform public._team_solo();
  select * into c from public.team_commenti where id = p_id;
  if c.id is null or c.eliminato_il is not null then raise exception 'TEAM: commento non trovato'; end if;
  if c.autore <> auth.uid() and not public.is_admin() then raise exception 'TEAM: puoi eliminare solo i tuoi commenti' using errcode = '42501'; end if;
  v_all := c.allegati;
  update public.team_commenti set eliminato_il = now(), testo = '', testo_h = '', link = '[]'::jsonb, allegati = '[]'::jsonb, updated_at = now() where id = p_id;
  delete from public.notifiche where (tipo in ('commento', 'richiesta', 'richiesta_fatta') and rif = p_id::text)
     or (tipo = 'menzione' and rif in (select m.id::text from public.menzioni m where m.ambito = 'commento' and m.rif = p_id::text));
  delete from public.menzioni where ambito = 'commento' and rif = p_id::text;
  if c.ambito = 'documento' then
    perform public._doc_event(c.rif, 'commento_eliminato', '', '', coalesce(auth.jwt() ->> 'email', ''), jsonb_build_object('cid', c.id, 'richiesta', c.richiesta_per is not null));
  end if;
  return jsonb_build_object('ok', true, 'allegati', v_all);
end $$;

-- 4) richieste: fatta / riaperta, elenco per la campanella, conteggi per gli elenchi --------------------------------------
create or replace function public.team_richiesta_stato(p_id uuid, p_stato text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid(); c public.team_commenti; w uuid; v_nome text; v_tit jsonb;
begin
  perform public._team_solo();
  if p_stato not in ('aperta', 'fatta') then raise exception 'TEAM: stato non valido'; end if;
  select * into c from public.team_commenti where id = p_id;
  if c.id is null or c.eliminato_il is not null or c.richiesta_per is null then raise exception 'TEAM: richiesta non trovata'; end if;
  if u <> c.autore and u <> c.richiesta_per then raise exception 'TEAM: la segna fatta chi l''ha ricevuta o chi l''ha aperta' using errcode = '42501'; end if;
  if c.richiesta_stato = p_stato then return public._team_commento_json(c); end if;
  update public.team_commenti set richiesta_stato = p_stato,
         richiesta_chiusa_il = case when p_stato = 'fatta' then now() end, richiesta_chiusa_da = case when p_stato = 'fatta' then u end
   where id = p_id returning * into c;
  -- avviso all'altra persona
  w := case when u = c.autore then c.richiesta_per else c.autore end;
  v_nome := public._team_nome(u); v_tit := public._team_elemento_titolo(c.ambito, c.rif);
  if w is not null and w <> u and exists (select 1 from public.utenti_profilo pp where pp.user_id = w and pp.tipo = 'team' and not pp.sospeso) then
    insert into public.notifiche (tipo, doc_id, cliente, voce, numero, metodo, autore, per, rif, chiave)
    values (case when p_stato = 'fatta' then 'richiesta_fatta' else 'richiesta' end, case when c.ambito = 'documento' then c.rif end, nullif(v_nome, ''),
            left(coalesce(v_tit ->> 'titolo', ''), 140), c.ambito || '|' || c.rif, c.ambito, u, w, c.id::text,
            p_stato || ':' || c.id || ':' || w || ':' || floor(extract(epoch from clock_timestamp()))::bigint)
    on conflict (chiave) do nothing;
  end if;
  if c.ambito = 'documento' then
    perform public._doc_event(c.rif, case when p_stato = 'fatta' then 'richiesta_fatta' else 'richiesta_riaperta' end, '', '', coalesce(auth.jwt() ->> 'email', ''),
      jsonb_build_object('cid', c.id, 'per', public._team_nome(c.richiesta_per)));
  end if;
  return public._team_commento_json(c);
end $$;

-- richieste che mi riguardano (a me o da me): aperte, oppure anche quelle fatte negli ultimi 60 giorni
create or replace function public.team_richieste(p_tutte boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare u uuid := auth.uid();
begin
  perform public._team_solo();
  return jsonb_build_object(
    'righe', coalesce((select jsonb_agg(x.j order by x.ap desc, x.at desc) from (
        select c.richiesta_stato = 'aperta' as ap, c.created_at as at,
               jsonb_build_object('id', c.id, 'ambito', c.ambito, 'rif', c.rif, 'at', c.created_at, 'stato', c.richiesta_stato, 'a_me', c.richiesta_per = u, 'da_me', c.autore = u,
                 'autore', public._team_nome(c.autore), 'per_nome', public._team_nome(c.richiesta_per), 'testo', left(c.testo, 300),
                 'chiusa_il', c.richiesta_chiusa_il, 'titolo', public._team_elemento_titolo(c.ambito, c.rif) ->> 'titolo', 'tipo', d.tipo) as j
          from public.team_commenti c left join public.documenti d on c.ambito = 'documento' and d.id = c.rif
         where c.richiesta_per is not null and c.eliminato_il is null and (c.richiesta_per = u or c.autore = u)
           and (c.richiesta_stato = 'aperta' or (coalesce(p_tutte, false) and c.richiesta_chiusa_il > now() - interval '60 days'))
           and (c.ambito <> 'documento' or d.id is not null)
         order by (c.richiesta_stato = 'aperta') desc, c.created_at desc limit 150) x), '[]'::jsonb),
    'aperte_a_me', (select count(*) from public.team_commenti c where c.richiesta_per = u and c.richiesta_stato = 'aperta' and c.eliminato_il is null
                      and (c.ambito <> 'documento' or exists (select 1 from public.documenti d where d.id = c.rif))));
end $$;

-- per gli elenchi del team (documenti, rate, scheda cliente): commenti, richieste aperte, aperte per me
create or replace function public.doc_commenti_conteggi(p_ids text[]) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare u uuid := auth.uid();
begin
  if u is null or not public.is_team() then return '{}'::jsonb; end if;
  if coalesce(array_length(p_ids, 1), 0) > 1000 then raise exception 'TEAM: troppi documenti'; end if;
  return coalesce((select jsonb_object_agg(x.rif, jsonb_build_object('n', x.n, 'a', x.a, 'm', x.m)) from (
      select c.rif, count(*) as n, count(*) filter (where c.richiesta_stato = 'aperta') as a,
             count(*) filter (where c.richiesta_stato = 'aperta' and c.richiesta_per = u) as m
        from public.team_commenti c where c.ambito = 'documento' and c.rif = any(p_ids) and c.eliminato_il is null group by c.rif) x), '{}'::jsonb);
end $$;

-- 5) avvisi: «richiesta» e «richiesta_fatta» solo al destinatario --------------------------------------------------------
create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  /* (3q) */
  select n.autore is distinct from auth.uid() and case
    when n.tipo in ('menzione', 'commento', 'richiesta', 'richiesta_fatta') then coalesce(n.per = auth.uid(), false) and public.is_staff()
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    when n.tipo = 'sospensione' then public.is_admin() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;

-- 6) storico delle azioni scritto dal database --------------------------------------------------------------------------
-- chi agisce: l'email di chi è collegato; il cliente sul link con PIN; «sistema» per le funzioni di servizio
create or replace function public._storico_chi() returns text
language sql stable security definer set search_path = public as $$
  select case when auth.uid() is not null then coalesce(auth.jwt() ->> 'email', '')
              when coalesce(auth.jwt() ->> 'role', '') = 'anon' then 'cliente (link+PIN)' else 'sistema' end
$$;

-- solo il team cambia le contabili: per chiunque altro il database rimette quelle di prima
create or replace function public._doc_contabili_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_old jsonb; v_meta jsonb;
begin
  if auth.uid() is null or public.is_team() then return new; end if;
  if (new.payload #> '{meta,contabili}') is not distinct from (old.payload #> '{meta,contabili}') then return new; end if;
  v_old := old.payload #> '{meta,contabili}'; v_meta := coalesce(new.payload -> 'meta', '{}'::jsonb);
  v_meta := case when v_old is null then v_meta - 'contabili' else v_meta || jsonb_build_object('contabili', v_old) end;
  new.payload := jsonb_set(coalesce(new.payload, '{}'::jsonb), '{meta}', v_meta, true);
  return new;
end $$;

create or replace function public._doc_storico() returns trigger
language plpgsql security definer set search_path = public as $$
/* (3q) creazione, salvataggi (sezioni cambiate, raggruppati ogni 10 minuti per persona), stati, contabili, eliminazione */
declare v_chi text := public._storico_chi(); v_sez jsonb; e record; ult public.doc_events; v_old jsonb; v_new jsonb; x jsonb; y jsonb;
begin
  begin
    if tg_op = 'INSERT' then
      perform public._doc_event(new.id, 'creato', '', '', v_chi, jsonb_strip_nulls(jsonb_build_object('tipo', new.tipo, 'stato', new.status, 'numero', nullif(new.numero, ''))));
      return null;
    end if;
    if tg_op = 'DELETE' then
      perform public._doc_event(old.id, 'eliminato', '', '', v_chi, jsonb_strip_nulls(jsonb_build_object('tipo', old.tipo, 'stato', old.status, 'numero', nullif(old.numero, ''))));
      -- conversazioni del documento eliminato: i commenti non sono più raggiungibili
      delete from public.notifiche where tipo in ('commento', 'richiesta', 'richiesta_fatta') and rif in (select c.id::text from public.team_commenti c where c.ambito = 'documento' and c.rif = old.id);
      delete from public.notifiche where tipo = 'menzione' and rif in (select m.id::text from public.menzioni m join public.team_commenti c on m.ambito = 'commento' and m.rif = c.id::text
                                                                        where c.ambito = 'documento' and c.rif = old.id);
      delete from public.menzioni m using public.team_commenti c where m.ambito = 'commento' and m.rif = c.id::text and c.ambito = 'documento' and c.rif = old.id;
      delete from public.team_commenti where ambito = 'documento' and rif = old.id;
      return null;
    end if;
    -- cambio di stato
    if new.status is distinct from old.status then
      perform public._doc_event(new.id, 'stato', '', '', v_chi, jsonb_build_object('da', old.status, 'a', new.status));
    end if;
    -- contenuto: sezioni cambiate (firma e dati interni esclusi)
    select coalesce(jsonb_agg(k order by k), '[]'::jsonb) into v_sez from (
      select k from jsonb_object_keys(coalesce(new.payload, '{}'::jsonb) - 'meta' - 'sign') k
      union select k from jsonb_object_keys(coalesce(old.payload, '{}'::jsonb) - 'meta' - 'sign') k) z
     where (new.payload -> z.k) is distinct from (old.payload -> z.k);
    if jsonb_array_length(v_sez) > 0 then
      select * into ult from public.doc_events where doc_id = new.id order by at desc, id desc limit 1;
      if ult.id is not null and ult.action = 'salvato' and ult.actor_id is not distinct from auth.uid() and ult.actor = v_chi and ult.at > now() - interval '10 minutes' then
        update public.doc_events set detail = jsonb_build_object(
            'sez', (select jsonb_agg(distinct s order by s) from (select jsonb_array_elements_text(coalesce(ult.detail -> 'sez', '[]'::jsonb)) s union select jsonb_array_elements_text(v_sez)) q),
            'n', coalesce((ult.detail ->> 'n')::int, 1) + 1, 'fino', now())
         where id = ult.id;
      else
        perform public._doc_event(new.id, 'salvato', '', '', v_chi, jsonb_build_object('sez', v_sez, 'n', 1));
      end if;
    end if;
    -- contabili (dati interni: payload.meta.contabili)
    v_old := coalesce(old.payload #> '{meta,contabili}', '[]'::jsonb); v_new := coalesce(new.payload #> '{meta,contabili}', '[]'::jsonb);
    if jsonb_typeof(v_old) <> 'array' then v_old := '[]'::jsonb; end if;
    if jsonb_typeof(v_new) <> 'array' then v_new := '[]'::jsonb; end if;
    if v_old is distinct from v_new then
      for x in select value from jsonb_array_elements(v_new) loop
        if coalesce(x ->> 'path', '') <> '' and not exists (select 1 from jsonb_array_elements(v_old) o where o.value ->> 'path' = x ->> 'path') then
          select value into y from jsonb_array_elements(v_old) o where o.value ->> 'path' = x ->> 'sostituisce' limit 1;
          perform public._doc_event(new.id, case when coalesce(x ->> 'sostituisce', '') <> '' then 'contabile_sostituita' else 'contabile_allegata' end, '', '', v_chi,
            jsonb_strip_nulls(jsonb_build_object('nome', x ->> 'name', 'voce', x #>> '{contabile,voce}', 'rata', x #> '{contabile,rata}', 'data', x #>> '{contabile,data}',
              'importo_c', x #> '{contabile,importo_c}', 'prima', case when y is not null then y ->> 'name' end)));
          y := null;
        end if;
      end loop;
      for x in select value from jsonb_array_elements(v_old) loop
        if coalesce(x ->> 'path', '') <> '' and not exists (select 1 from jsonb_array_elements(v_new) o where o.value ->> 'path' = x ->> 'path') then
          perform public._doc_event(new.id, 'contabile_rimossa', '', '', v_chi, jsonb_strip_nulls(jsonb_build_object('nome', x ->> 'name', 'voce', x #>> '{contabile,voce}')));
        end if;
      end loop;
    end if;
  exception when others then raise warning 'storico del documento % non registrato: %', coalesce(new.id, old.id), sqlerrm;
  end;
  return null;
end $$;

-- incassi: messaggi inviati (solleciti, promemoria, avvisi, ricevute, link) e stato cambiato a mano
create or replace function public._incassi_storico() returns trigger
language plpgsql security definer set search_path = public as $$
/* (3q) */
declare v_ult text; e record; k int := 0;
begin
  begin
    v_ult := case when tg_op = 'UPDATE' then old.solleciti -> 0 ->> 'at' end;
    for e in select value as s from jsonb_array_elements(case when jsonb_typeof(new.solleciti) = 'array' then new.solleciti else '[]'::jsonb end) loop
      exit when v_ult is not null and coalesce(e.s ->> 'at', '') <= v_ult;
      exit when k >= 5;
      perform public._doc_event(new.doc_id, 'messaggio', coalesce(e.s ->> 'canale', ''), left(coalesce(e.s ->> 'a', ''), 120), coalesce(nullif(e.s ->> 'da', ''), public._storico_chi()),
        jsonb_strip_nulls(jsonb_build_object('tipo', coalesce(e.s ->> 'tipo', 'sollecito'), 'quota', e.s -> 'quota', 'rata', e.s ->> 'rata')));
      k := k + 1;
    end loop;
    if tg_op = 'UPDATE' and new.stato is distinct from old.stato and new.incassato_c is not distinct from old.incassato_c then
      perform public._doc_event(new.doc_id, 'incasso_stato', '', '', public._storico_chi(), jsonb_build_object('da', old.stato, 'a', new.stato));
    end if;
  exception when others then raise warning 'storico degli incassi di % non registrato: %', new.doc_id, sqlerrm;
  end;
  return null;
end $$;

drop trigger if exists documenti_contabili_guard on public.documenti;
create trigger documenti_contabili_guard before update of payload on public.documenti
  for each row execute function public._doc_contabili_guard();
drop trigger if exists documenti_storico on public.documenti;
create trigger documenti_storico after insert or update or delete on public.documenti
  for each row execute function public._doc_storico();
drop trigger if exists incassi_storico on public.incassi;
create trigger incassi_storico after insert or update of solleciti, stato on public.incassi
  for each row execute function public._incassi_storico();

-- 7) storico letto dall'app: per chi non è del team niente commenti, richieste e contabili --------------------------------
create or replace function public.list_doc_events(p_id text)
returns jsonb language sql stable security definer set search_path = public as $$
  /* (3q) */
  select case when exists (select 1 from public.documenti d where d.id = p_id
                           and (d.owner = auth.uid() or public.is_team() or public.is_member(d.id)))
  then coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'at', e.at, 'action', e.action, 'channel', e.channel, 'recipient', e.recipient,
                  'actor', e.actor, 'ip', e.ip, 'detail', e.detail) order by e.at desc, e.id desc)
                 from (select * from public.doc_events x where x.doc_id = p_id
                        and (public.is_team() or x.action not in ('commento', 'commento_eliminato', 'richiesta', 'richiesta_fatta', 'richiesta_riaperta',
                                                                 'contabile_allegata', 'contabile_sostituita', 'contabile_rimossa'))
                        order by x.at desc, x.id desc limit 1000) e), '[]'::jsonb)
  else '[]'::jsonb end
$$;

-- 8) versione ---------------------------------------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3q) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3q')
$$;

-- 9) permessi ----------------------------------------------------------------------------------------------------------
do $g$ declare f text; begin
  foreach f in array array['public._team_elemento(text, text)', 'public._team_elemento_titolo(text, text)', 'public._team_commento_json(public.team_commenti)',
                           'public._team_thread_vede(text, text, uuid)', 'public._team_nome(uuid)', 'public._storico_chi()',
                           'public._doc_contabili_guard()', 'public._doc_storico()', 'public._incassi_storico()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
  foreach f in array array['public.team_commento_salva(jsonb)', 'public.team_commento_elimina(uuid)', 'public.team_richiesta_stato(uuid, text)', 'public.team_richieste(boolean)',
                           'public.doc_commenti_conteggi(text[])', 'public.list_doc_events(text)', 'public.lp_db_versione()'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $g$;

commit;

-- Verifica (attese: tutte true)
select
  (select (public.lp_db_versione() ->> 'patch')) = '3q'                                                                                          as versione,
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'team_commenti' and column_name = 'richiesta_per') as colonne_richiesta,
  pg_get_constraintdef((select oid from pg_constraint where conname = 'team_commenti_ambito_check')) like '%documento%'                            as ambito_documento,
  exists (select 1 from pg_trigger where tgname = 'documenti_storico' and tgrelid = 'public.documenti'::regclass)                                   as trigger_documenti,
  exists (select 1 from pg_trigger where tgname = 'documenti_contabili_guard' and tgrelid = 'public.documenti'::regclass)                           as trigger_contabili,
  exists (select 1 from pg_trigger where tgname = 'incassi_storico' and tgrelid = 'public.incassi'::regclass)                                       as trigger_incassi,
  has_function_privilege('authenticated', 'public.team_richiesta_stato(uuid, text)', 'execute')                                                   as richieste_team,
  not has_function_privilege('anon', 'public.team_richieste(boolean)', 'execute')                                                                  as richieste_chiuse_anon,
  not has_function_privilege('authenticated', 'public._doc_storico()', 'execute')                                                                 as storico_interno,
  pg_get_functiondef('public._notifica_vede(public.notifiche)'::regprocedure) like '%(3q)%'                                                      as avvisi_3q,
  pg_get_functiondef('public.list_doc_events(text)'::regprocedure) like '%(3q)%'                                                                 as storico_filtrato,
  (select count(*) from backup.funzioni_20261217_3q) = 9                                                                                          as copia_9_funzioni;
