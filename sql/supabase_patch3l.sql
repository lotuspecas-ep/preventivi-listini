-- =====================================================================
-- Copia Commissioni · patch 3l · Report: attività con titolo e tag, settimana intera, preferenze, menzioni; smartworking (app v4.34)
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Dopo la 3h (notifiche) e la 3k (Report e Gestionale). Idempotente: si può rieseguire.
-- SQL Editor → incolla tutto → Run. Ritorno indietro: supabase_patch3l_indietro.sql
--
-- Decisioni di Edoardo (15/12/2026):
--   · ogni giorno del report è fatto di ATTIVITÀ: titolo («capitolo»), un tag, descrizione sotto;
--   · i tag sono una lista unica per tutto il team, gestita dagli amministratori (sta nelle impostazioni, chiave
--     «team», non qui): un solo tag per attività; ognuno vede per primi quelli della sua area;
--   · ogni persona ha un'area (Vendite, Innovation, Marketing, Auditing): è un'etichetta, non cambia chi legge i report;
--   · il report «a settimana intera» (niente giorni: un elenco di attività) lo sceglie ognuno nelle sue preferenze;
--   · MENZIONI: si può taggare un collega del team. Riceve un avviso nella campanella e può leggere SOLO quella
--     attività (o nota, segnalazione, richiesta), non il resto. Logica generale: tabella «menzioni», ambito + riferimento.
--     Le menzioni di un report partono quando chi scrive salva o invia, non con il salvataggio automatico.
--
--   · SMARTWORKING (aggiunto il 15/12/2026): si inserisce come una chiusura aziendale, vale per tutti, è lavoro da
--     remoto e non un'assenza. Terzo tipo nella tabella delle chiusure; la Home riceve quello in corso o il prossimo.
--
-- Compatibilità: una scheda rimasta sulla versione precedente dell'app salva solo il testo libero del giorno; in
-- quel caso le attività già scritte restano dove sono (il contenuto nuovo arriva con «v»: 2).
-- Sicurezza: la tabella «menzioni» non è leggibile direttamente; si passa dalle funzioni, che controllano is_team().
-- =====================================================================

-- 1) PREFERENZE DELL'UTENTE E REPORT A SETTIMANA INTERA -----------------------------------------------------------
alter table public.team_utente add column if not exists modo text not null default 'giorni';      -- giorni | settimana
alter table public.team_utente add column if not exists area text not null default '';            -- chiave dell'area (vendite, innovation…)
alter table public.team_utente add column if not exists tag_pref jsonb not null default '[]'::jsonb;   -- tag in evidenza, per primi nell'elenco
alter table public.team_report add column if not exists modo text not null default 'giorni';
alter table public.team_report add column if not exists attivita jsonb not null default '[]'::jsonb;   -- attività della settimana intera
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'team_utente_modo_ck') then
    alter table public.team_utente add constraint team_utente_modo_ck check (modo in ('giorni','settimana')); end if;
  if not exists (select 1 from pg_constraint where conname = 'team_report_modo_ck') then
    alter table public.team_report add constraint team_report_modo_ck check (modo in ('giorni','settimana')); end if;
end $$;

-- 2) MENZIONI -------------------------------------------------------------------------------------------------------
create table if not exists public.menzioni (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  autore uuid not null,
  utente uuid not null,                                   -- chi è stato taggato
  ambito text not null check (ambito in ('report','nota','segnalazione','voce')),
  rif text not null,                                      -- report: <id report>:<id attività>; nota e segnalazione: id; voce: id
  titolo text not null default '',                        -- copia di ciò che il taggato può leggere
  testo text not null default '',
  extra jsonb not null default '{}'::jsonb,               -- tag, giorno, settimana, periodo
  letto_il timestamptz,
  updated_at timestamptz not null default now(),
  unique (ambito, rif, utente)
);
create index if not exists menzioni_utente on public.menzioni (utente, id desc);
alter table public.menzioni enable row level security;
revoke all on public.menzioni from public, anon, authenticated;
grant select, insert, update, delete on public.menzioni to service_role;

-- l'avviso di una menzione è per una persona sola
alter table public.notifiche add column if not exists per uuid;
alter table public.notifiche add column if not exists rif text;

create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  select n.autore is distinct from auth.uid() and case
    when n.tipo = 'menzione' then coalesce(n.per = auth.uid(), false) and public.is_team()
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;
create or replace function public._notifica_json(n public.notifiche, p_letto bigint) returns jsonb
language sql stable set search_path = public as $$
  select jsonb_build_object('id', n.id, 'at', n.at, 'tipo', n.tipo, 'doc_id', n.doc_id, 'quota', n.quota, 'importo_c', n.importo_c,
    'cliente', n.cliente, 'numero', n.numero, 'voce', n.voce, 'metodo', n.metodo, 'letta', n.id <= p_letto, 'rif', n.rif)
$$;

-- allinea le menzioni di un contenuto: aggiunge le nuove (con l'avviso), aggiorna il testo delle altre, toglie quelle sparite
create or replace function public._menzioni_sync(p_ambito text, p_rif text, p_ids uuid[], p_titolo text, p_testo text, p_extra jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid(); v_ids uuid[]; x uuid; m_id bigint; nuova boolean; n int := 0; v_nome text;
begin
  select coalesce(array_agg(distinct p.user_id), '{}'::uuid[]) into v_ids from public.utenti_profilo p
   where p.user_id = any(coalesce(p_ids, '{}'::uuid[])) and p.tipo = 'team' and not p.sospeso and p.user_id <> u;
  if coalesce(array_length(v_ids, 1), 0) > 10 then raise exception 'TEAM: al massimo 10 persone taggate per volta'; end if;
  delete from public.notifiche where tipo = 'menzione' and rif in
    (select m.id::text from public.menzioni m where m.ambito = p_ambito and m.rif = p_rif and m.autore = u and not (m.utente = any(v_ids)));
  delete from public.menzioni m where m.ambito = p_ambito and m.rif = p_rif and m.autore = u and not (m.utente = any(v_ids));
  select btrim(coalesce(nome, '') || ' ' || coalesce(cognome, '')) into v_nome from public.utenti_profilo where user_id = u;
  foreach x in array v_ids loop
    insert into public.menzioni (autore, utente, ambito, rif, titolo, testo, extra)
    values (u, x, p_ambito, p_rif, left(coalesce(p_titolo, ''), 200), left(coalesce(p_testo, ''), 8000), coalesce(p_extra, '{}'::jsonb))
    on conflict (ambito, rif, utente) do update set titolo = excluded.titolo, testo = excluded.testo, extra = excluded.extra, updated_at = now()
    returning id, (xmax = 0) into m_id, nuova;
    if nuova then
      insert into public.notifiche (tipo, cliente, voce, metodo, autore, per, rif, chiave)
      values ('menzione', nullif(v_nome, ''), left(coalesce(nullif(btrim(p_titolo), ''), p_testo, ''), 140), p_ambito, u, x, m_id::text, 'menzione:' || m_id)
      on conflict (chiave) do nothing;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public._menzioni_sync(text, text, uuid[], text, text, jsonb) from public, anon, authenticated;
grant execute on function public._menzioni_sync(text, text, uuid[], text, text, jsonb) to service_role;

-- 3) ATTIVITÀ DEL REPORT --------------------------------------------------------------------------------------------
-- ripulisce un elenco di attività: [{id, t: titolo, k: tag, x: descrizione, m: [id dei colleghi taggati]}]
create or replace function public._team_cap(p jsonb) returns jsonb
language plpgsql set search_path = public as $$
declare o jsonb := '[]'::jsonb; e jsonb; t text; x text; k text; v_id text; m jsonb;
begin
  if p is null or jsonb_typeof(p) <> 'array' then return o; end if;
  if jsonb_array_length(p) > 40 then raise exception 'TEAM: troppe attività (al massimo 40 per giorno)'; end if;
  for e in select * from jsonb_array_elements(p) loop
    if jsonb_typeof(e) <> 'object' then continue; end if;
    t := left(btrim(coalesce(e ->> 't', '')), 160); x := left(coalesce(e ->> 'x', ''), 8000); k := coalesce(e ->> 'k', ''); v_id := coalesce(e ->> 'id', '');
    if t = '' and btrim(x) = '' then continue; end if;
    if k !~ '^[a-z0-9_-]{0,24}$' then k := ''; end if;
    if v_id !~ '^[a-z0-9]{4,16}$' then v_id := substr(md5(random()::text || clock_timestamp()::text), 1, 8); end if;
    m := case when jsonb_typeof(e -> 'm') = 'array'
           then coalesce((select jsonb_agg(s.v) from (select distinct v from jsonb_array_elements_text(e -> 'm') v where v ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' limit 10) s), '[]'::jsonb)
           else '[]'::jsonb end;
    o := o || jsonb_build_array(jsonb_build_object('id', v_id, 't', t, 'k', k, 'x', x, 'm', m));
  end loop;
  return o;
end $$;

create or replace function public.team_report_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.team_report; old public.team_report; u uuid := auth.uid(); v_s date := nullif(p ->> 'settimana', '')::date; v_g jsonb := coalesce(p -> 'giorni', '{}'::jsonb);
  v_stato text := coalesce(nullif(p ->> 'stato', ''), 'bozza'); k text; v_v2 boolean := coalesce(nullif(p ->> 'v', '')::int, 1) >= 2;
  v_o jsonb := '{}'::jsonb; v_d jsonb; v_cap jsonb; v_att text; v_modo text; v_sett jsonb; e jsonb; v_rif text; v_vivi text[] := '{}'::text[];
begin
  perform public._team_solo();
  if v_s is null or extract(isodow from v_s) <> 1 then raise exception 'TEAM: la settimana parte dal lunedì'; end if;
  if v_stato not in ('bozza','inviato') then raise exception 'TEAM: stato non valido'; end if;
  if jsonb_typeof(v_g) <> 'object' or octet_length(v_g::text) > 400000 then raise exception 'TEAM: contenuto del report non valido o troppo lungo'; end if;
  select * into old from public.team_report where user_id = u and settimana = v_s;
  for k in select jsonb_object_keys(v_g) loop
    if k !~ '^\d{4}-\d{2}-\d{2}$' or k::date < v_s or k::date > v_s + 6 then raise exception 'TEAM: giorno fuori dalla settimana (%)', k; end if;
    v_d := v_g -> k; if jsonb_typeof(v_d) <> 'object' then continue; end if;
    v_att := left(coalesce(v_d ->> 'att', ''), 20000);
    -- una scheda rimasta alla versione precedente manda solo il testo libero: le attività già scritte restano
    v_cap := case when v_v2 then public._team_cap(v_d -> 'cap') else coalesce(old.giorni -> k -> 'cap', '[]'::jsonb) end;
    if btrim(v_att) <> '' or jsonb_array_length(v_cap) > 0 then
      v_o := v_o || jsonb_build_object(k, (case when btrim(v_att) <> '' then jsonb_build_object('att', v_att) else '{}'::jsonb end)
                                        || (case when jsonb_array_length(v_cap) > 0 then jsonb_build_object('cap', v_cap) else '{}'::jsonb end));
    end if;
  end loop;
  if v_v2 then
    v_modo := coalesce(nullif(p ->> 'modo', ''), 'giorni'); v_sett := public._team_cap(p -> 'attivita');
    if v_modo not in ('giorni','settimana') then raise exception 'TEAM: modo del report non valido'; end if;
  else
    v_modo := coalesce(old.modo, 'giorni'); v_sett := coalesce(old.attivita, '[]'::jsonb);
    for k in select jsonb_object_keys(coalesce(old.giorni, '{}'::jsonb)) loop
      if not (v_o ? k) and jsonb_array_length(coalesce(old.giorni -> k -> 'cap', '[]'::jsonb)) > 0 then v_o := v_o || jsonb_build_object(k, jsonb_build_object('cap', old.giorni -> k -> 'cap')); end if;
    end loop;
  end if;
  insert into public.team_report (user_id, settimana, stato, giorni, sintesi, inviato_il, modo, attivita)
  values (u, v_s, v_stato, v_o, left(coalesce(p ->> 'sintesi', ''), 20000), case when v_stato = 'inviato' then now() end, v_modo, v_sett)
  on conflict (user_id, settimana) do update set stato = excluded.stato, giorni = excluded.giorni, sintesi = excluded.sintesi, modo = excluded.modo, attivita = excluded.attivita,
    inviato_il = case when excluded.stato = 'inviato' then coalesce(public.team_report.inviato_il, now()) else null end, updated_at = now()
  returning * into r;
  -- menzioni: partono quando chi scrive salva o invia, non con il salvataggio automatico della bozza
  if v_v2 and (coalesce((p ->> 'notifica')::boolean, false) or v_stato = 'inviato') then
    for k, e in select g.key, c.value from jsonb_each(r.giorni) g, jsonb_array_elements(coalesce(g.value -> 'cap', '[]'::jsonb)) c
                union all select null, c.value from jsonb_array_elements(r.attivita) c loop
      if jsonb_array_length(coalesce(e -> 'm', '[]'::jsonb)) > 0 then
        v_rif := r.id::text || ':' || (e ->> 'id');
        perform public._menzioni_sync('report', v_rif, array(select v::uuid from jsonb_array_elements_text(e -> 'm') v), e ->> 't', e ->> 'x',
          jsonb_build_object('tag', e ->> 'k', 'giorno', k, 'settimana', v_s));
        v_vivi := v_vivi || v_rif;
      end if;
    end loop;
    delete from public.notifiche where tipo = 'menzione' and rif in
      (select m.id::text from public.menzioni m where m.ambito = 'report' and m.autore = u and m.rif like r.id::text || ':%' and not (m.rif = any(v_vivi)));
    delete from public.menzioni m where m.ambito = 'report' and m.autore = u and m.rif like r.id::text || ':%' and not (m.rif = any(v_vivi));
  end if;
  return jsonb_build_object('id', r.id, 'stato', r.stato, 'giorni', r.giorni, 'sintesi', r.sintesi, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at, 'modo', r.modo, 'attivita', r.attivita);
end $$;

create or replace function public.team_report_get(p_settimana date, p_user uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r public.team_report; t public.team_utente; v_u uuid := coalesce(p_user, auth.uid()); v_s date := public._team_lunedi(p_settimana);
begin
  perform public._team_solo();
  if v_u is distinct from auth.uid() and not public.is_admin() then raise exception 'TEAM: i report dei colleghi li leggono solo gli amministratori' using errcode = '42501'; end if;
  select * into r from public.team_report where user_id = v_u and settimana = v_s;
  select * into t from public.team_utente where user_id = v_u;
  return jsonb_build_object('settimana', v_s, 'user_id', v_u, 'mio', v_u is not distinct from auth.uid(),
    'report', case when r.id is null then null else jsonb_build_object('id', r.id, 'stato', r.stato, 'giorni', r.giorni, 'sintesi', r.sintesi, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at,
      'modo', r.modo, 'attivita', r.attivita) end,
    'pref', jsonb_build_object('modo', coalesce(t.modo, 'giorni'), 'area', coalesce(t.area, '')),
    'note', coalesce((select jsonb_agg(public._team_nota_json(n) order by n.created_at) from public.team_note n where n.user_id = v_u and n.settimana = v_s), '[]'::jsonb));
end $$;

-- elenco dei report in un periodo (come nella 3k), con l'area di ogni persona e come compila il report
create or replace function public.team_report_elenco(p_dal date, p_al date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a boolean; u uuid := auth.uid();
begin
  perform public._team_solo(); a := public.is_admin();
  if p_dal is null or p_al is null or p_al < p_dal or p_al - p_dal > 800 then raise exception 'TEAM: periodo non valido'; end if;
  return jsonb_build_object(
    'utenti', coalesce((select jsonb_agg(jsonb_build_object('user_id', x.user_id, 'nome', x.nome, 'cognome', x.cognome, 'email', x.email, 'io', x.user_id = u,
          'prom_on', coalesce(t.prom_on, true), 'prom_giorno', coalesce(t.prom_giorno, 5), 'prom_ora', to_char(coalesce(t.prom_ora, '11:00'::time), 'HH24:MI'),
          'area', coalesce(t.area, ''), 'modo', coalesce(t.modo, 'giorni')) order by x.nome, x.cognome)
        from public.utenti_profilo x left join public.team_utente t on t.user_id = x.user_id
       where x.tipo = 'team' and not x.sospeso and (a or x.user_id = u)), '[]'::jsonb),
    'report', coalesce((select jsonb_agg(jsonb_build_object('user_id', r.user_id, 'settimana', r.settimana, 'stato', r.stato, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at,
          'note', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'nota'),
          'alte', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'nota' and n.priorita = 'alta' and not n.chiusa),
          'segnalazioni', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'segnalazione')) order by r.settimana desc)
        from public.team_report r where r.settimana between public._team_lunedi(p_dal) and p_al and (a or r.user_id = u)), '[]'::jsonb));
end $$;

-- 4) PREFERENZE E COLLEGHI ------------------------------------------------------------------------------------------
-- colleghi del team che si possono taggare: solo nome e area, niente email
create or replace function public.team_colleghi() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._team_solo();
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', p.user_id, 'nome', p.nome, 'cognome', p.cognome, 'area', coalesce(t.area, ''), 'io', p.user_id = auth.uid()) order by p.nome, p.cognome)
    from public.utenti_profilo p left join public.team_utente t on t.user_id = p.user_id where p.tipo = 'team' and not p.sospeso), '[]'::jsonb);
end $$;

create or replace function public.team_preferenze(p_user uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare t public.team_utente; v_u uuid := coalesce(p_user, auth.uid());
begin
  perform public._team_solo();
  if v_u is distinct from auth.uid() and not public.is_admin() then raise exception 'TEAM: operazione riservata agli amministratori' using errcode = '42501'; end if;
  select * into t from public.team_utente where user_id = v_u;
  return jsonb_build_object('user_id', v_u, 'modo', coalesce(t.modo, 'giorni'), 'area', coalesce(t.area, ''), 'tag_pref', coalesce(t.tag_pref, '[]'::jsonb),
    'on', coalesce(t.prom_on, true), 'giorno', coalesce(t.prom_giorno, 5), 'ora', to_char(coalesce(t.prom_ora, '11:00'::time), 'HH24:MI'),
    'menzioni_nuove', case when v_u = auth.uid() then (select count(*) from public.menzioni m where m.utente = v_u and m.letto_il is null) end);
end $$;

-- p: {user (solo amministratori), modo, area, tag_pref}: cambia solo ciò che arriva
create or replace function public.team_preferenze_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_u uuid := coalesce(nullif(p ->> 'user', '')::uuid, auth.uid()); v_modo text := p ->> 'modo'; v_area text := p ->> 'area'; v_tag jsonb := p -> 'tag_pref';
begin
  perform public._team_solo();
  if v_u is distinct from auth.uid() and not public.is_admin() then raise exception 'TEAM: operazione riservata agli amministratori' using errcode = '42501'; end if;
  if not exists (select 1 from public.utenti_profilo x where x.user_id = v_u and x.tipo = 'team') then raise exception 'TEAM: utente non trovato'; end if;
  if v_modo is not null and v_modo not in ('giorni','settimana') then raise exception 'TEAM: modo del report non valido'; end if;
  if v_area is not null and v_area !~ '^[a-z0-9_-]{0,24}$' then raise exception 'TEAM: area non valida'; end if;
  if v_tag is not null then
    if jsonb_typeof(v_tag) <> 'array' or jsonb_array_length(v_tag) > 12 then raise exception 'TEAM: tag in evidenza non validi'; end if;
    v_tag := coalesce((select jsonb_agg(s.v) from (select distinct v from jsonb_array_elements_text(v_tag) v where v ~ '^[a-z0-9_-]{1,24}$') s), '[]'::jsonb);
  end if;
  insert into public.team_utente (user_id, modo, area, tag_pref) values (v_u, coalesce(v_modo, 'giorni'), coalesce(v_area, ''), coalesce(v_tag, '[]'::jsonb))
  on conflict (user_id) do update set modo = coalesce(v_modo, public.team_utente.modo), area = coalesce(v_area, public.team_utente.area),
    tag_pref = coalesce(v_tag, public.team_utente.tag_pref), updated_at = now();
  return public.team_preferenze(v_u);
end $$;

-- 5) MENZIONI: FUNZIONI PER L'APP -----------------------------------------------------------------------------------
-- note, segnalazioni e richieste di assenza: l'app chiama questa funzione dopo aver salvato il contenuto.
-- Il testo che il taggato potrà leggere lo prende il database dalla riga, non dall'app.
create or replace function public.team_menzioni_imposta(p_ambito text, p_rif text, p_ids uuid[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid(); n public.team_note; v public.team_voci; d public.team_dipendenti; k int;
begin
  perform public._team_solo();
  if p_rif is null or p_rif !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then raise exception 'TEAM: riferimento non valido'; end if;
  if p_ambito in ('nota','segnalazione') then
    select * into n from public.team_note where id = p_rif::uuid and user_id = u and tipo = p_ambito;
    if not found then raise exception 'TEAM: nota non trovata'; end if;
    k := public._menzioni_sync(p_ambito, p_rif, p_ids, n.titolo, n.testo, jsonb_build_object('priorita', n.priorita, 'settimana', n.settimana, 'giorno', n.giorno));
  elsif p_ambito = 'voce' then
    select * into v from public.team_voci where id = p_rif::uuid; if not found then raise exception 'TEAM: voce non trovata'; end if;
    select * into d from public.team_dipendenti where id = v.dipendente_id;
    if not (public.is_admin() or d.user_id is not distinct from u) then raise exception 'TEAM: puoi taggare solo nelle tue richieste' using errcode = '42501'; end if;
    -- il motivo riservato (malattia, Legge 104) non passa: al collega arriva «assente»
    k := public._menzioni_sync('voce', p_rif, p_ids, case when v.tipo in ('malattia','l104') then 'assente' else v.tipo end, v.nota,
      jsonb_build_object('dal', v.dal, 'al', v.al, 'ore', v.ore, 'di', btrim(d.nome || ' ' || d.cognome)));
  else raise exception 'TEAM: ambito non valido';
  end if;
  return jsonb_build_object('ok', true, 'nuove', k);
end $$;

-- le menzioni che mi riguardano, dalla più recente; quelle il cui contenuto non esiste più non compaiono
create or replace function public.team_menzioni(p_n int default 50) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare u uuid := auth.uid();
begin
  perform public._team_solo();
  return jsonb_build_object(
    'righe', coalesce((select jsonb_agg(x.j order by x.id desc) from (
        select m.id, jsonb_build_object('id', m.id, 'at', m.at, 'ambito', m.ambito, 'titolo', m.titolo, 'testo', m.testo, 'extra', m.extra, 'letta', m.letto_il is not null,
                 'autore', btrim(coalesce(p.nome, '') || ' ' || coalesce(p.cognome, '')), 'autore_id', m.autore) as j
          from public.menzioni m left join public.utenti_profilo p on p.user_id = m.autore
         where m.utente = u and case m.ambito
                 when 'report' then exists (select 1 from public.team_report r where r.id::text = split_part(m.rif, ':', 1))
                 when 'voce' then exists (select 1 from public.team_voci v where v.id::text = m.rif)
                 else exists (select 1 from public.team_note n where n.id::text = m.rif) end
         order by m.id desc limit greatest(1, least(coalesce(p_n, 50), 200))) x), '[]'::jsonb),
    'non_lette', (select count(*) from public.menzioni m where m.utente = u and m.letto_il is null));
end $$;

create or replace function public.team_menzioni_lette() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._team_solo();
  update public.menzioni set letto_il = now() where utente = auth.uid() and letto_il is null;
  return jsonb_build_object('ok', true);
end $$;

-- 6) SMARTWORKING: terzo tipo accanto a chiusura aziendale e festivo locale -----------------------------------------
-- Si inserisce come le chiusure (Gestionale → Impostazioni) e vale per tutti. È un giorno di LAVORO da remoto:
-- non è un'assenza, non tocca ferie, ore e buste paga. Se lo stesso giorno c'è una chiusura o un festivo, vincono loro.
do $$ declare c record; begin
  for c in select conname from pg_constraint where conrelid = 'public.team_chiusure'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%tipo%' loop
    execute format('alter table public.team_chiusure drop constraint %I', c.conname);
  end loop;
  alter table public.team_chiusure add constraint team_chiusure_tipo_check check (tipo in ('chiusura','festivo','smartworking'));
end $$;

create or replace function public.team_chiusura_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.team_chiusure; v_id uuid := nullif(p ->> 'id', '')::uuid; v_dal date := nullif(p ->> 'dal', '')::date; v_al date := coalesce(nullif(p ->> 'al', '')::date, nullif(p ->> 'dal', '')::date);
  v_tipo text := coalesce(nullif(p ->> 'tipo', ''), 'chiusura');
begin
  perform public._team_admin();
  if v_dal is null or v_al < v_dal then raise exception 'TEAM: date non valide'; end if;
  if v_al - v_dal > 62 then raise exception 'TEAM: periodo troppo lungo (al massimo 2 mesi)'; end if;
  if btrim(coalesce(p ->> 'titolo', '')) = '' then raise exception 'TEAM: scrivi il titolo'; end if;
  if v_tipo not in ('chiusura','festivo','smartworking') then raise exception 'TEAM: tipo non valido'; end if;
  if v_id is null then
    -- le festività nazionali si aggiungono in blocco: la stessa data con lo stesso tipo non si duplica
    select * into c from public.team_chiusure where dal = v_dal and al = v_al and tipo = v_tipo limit 1;
    if c.id is null then
      insert into public.team_chiusure (dal, al, titolo, tipo) values (v_dal, v_al, left(btrim(p ->> 'titolo'), 120), v_tipo) returning * into c;
    end if;
  else
    update public.team_chiusure set dal = v_dal, al = v_al, titolo = left(btrim(p ->> 'titolo'), 120), tipo = v_tipo where id = v_id returning * into c;
    if c.id is null then raise exception 'TEAM: voce non trovata'; end if;
  end if;
  return jsonb_build_object('id', c.id, 'dal', c.dal, 'al', c.al, 'titolo', c.titolo, 'tipo', c.tipo);
end $$;

create or replace function public.team_home() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a boolean; u uuid := auth.uid(); mio uuid; oggi date := (now() at time zone 'Europe/Rome')::date; lun date; r public.team_report; t public.team_utente;
begin
  perform public._team_solo(); a := public.is_admin(); lun := public._team_lunedi(oggi);
  select id into mio from public.team_dipendenti where user_id = u;
  select * into r from public.team_report where user_id = u and settimana = lun;
  select * into t from public.team_utente where user_id = u;
  return jsonb_build_object('admin', a, 'dipendente', mio is not null, 'oggi', oggi, 'settimana', lun,
    'report', case when r.id is null then null else jsonb_build_object('stato', r.stato, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at) end,
    -- settimana scorsa: serve al promemoria del lunedì («il report della settimana scorsa non è stato inviato»)
    'report_prec', (select x.stato from public.team_report x where x.user_id = u and x.settimana = lun - 7),
    'promemoria', jsonb_build_object('on', coalesce(t.prom_on, true), 'giorno', coalesce(t.prom_giorno, 5), 'ora', to_char(coalesce(t.prom_ora, '11:00'::time), 'HH24:MI')),
    'note_alte', (select count(*) from public.team_note n where n.user_id = u and n.tipo = 'nota' and n.priorita = 'alta' and not n.chiusa),
    'segn_aperte', (select count(*) from public.team_note n where n.user_id = u and n.tipo = 'segnalazione' and n.supsis_il is null),
    'report_team', case when a then jsonb_build_object(
        'inviati', (select count(*) from public.team_report x join public.utenti_profilo p on p.user_id = x.user_id and p.tipo = 'team' and not p.sospeso where x.settimana = lun and x.stato = 'inviato'),
        'totale', (select count(*) from public.utenti_profilo p where p.tipo = 'team' and not p.sospeso)) end,
    'mie_attesa', (select count(*) from public.team_voci v where v.dipendente_id = mio and v.stato = 'richiesta'),
    'da_approvare', case when a then (select count(*) from public.team_voci v where v.stato = 'richiesta') end,
    'assenti_oggi', coalesce((select jsonb_agg(jsonb_build_object('nome', d.nome, 'cognome', d.cognome, 'ore', v.ore,
          'tipo', case when a or d.user_id is not distinct from u or v.tipo not in ('malattia','l104') then v.tipo else 'assente' end) order by d.ordine, d.nome)
        from public.team_voci v join public.team_dipendenti d on d.id = v.dipendente_id and d.attivo
       where v.stato = 'approvata' and v.tipo in ('ferie','permesso','malattia','l104','recupero') and oggi between v.dal and v.al
         and coalesce((d.orario ->> extract(isodow from oggi)::int::text)::numeric, 0) > 0), '[]'::jsonb),
    'chiusura', (select jsonb_build_object('dal', c.dal, 'al', c.al, 'titolo', c.titolo, 'tipo', c.tipo) from public.team_chiusure c where c.al >= oggi and c.tipo = 'chiusura' order by c.dal limit 1),
    -- v4.34: lo smartworking in corso o il prossimo (la Home dice «oggi smartworking»)
    'smartworking', (select jsonb_build_object('dal', c.dal, 'al', c.al, 'titolo', c.titolo) from public.team_chiusure c where c.al >= oggi and c.tipo = 'smartworking' order by c.dal limit 1));
end $$;

-- 7) PERMESSI -------------------------------------------------------------------------------------------------------
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and (p.proname like 'team\_%' or p.proname like '\_team\_%') loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
    execute 'grant execute on function ' || f || ' to service_role';
    if f like 'team\_%' or f like 'public.team\_%' then execute 'grant execute on function ' || f || ' to authenticated'; end if;
  end loop;
end $$;

select 'patch 3l applicata: attività, settimana intera, preferenze, menzioni e smartworking (' ||
  (select count(*) from information_schema.columns where table_schema = 'public' and table_name in ('team_utente','team_report') and column_name in ('modo','area','tag_pref','attivita')) || ' colonne nuove su 5, ' ||
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'team\_%') || ' funzioni team, tabella menzioni ' ||
  (select case when count(*) = 1 then 'pronta' else 'MANCANTE' end from information_schema.tables where table_schema = 'public' and table_name = 'menzioni') || ', smartworking ' ||
  (select case when count(*) = 1 then 'ammesso' else 'NON AMMESSO' end from pg_constraint where conrelid = 'public.team_chiusure'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%smartworking%') || ')' as esito;
