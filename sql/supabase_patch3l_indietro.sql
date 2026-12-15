-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3l (app v4.34)
-- Riporta report, notifiche e preferenze com'erano dopo la 3k.
-- ATTENZIONE: cancella i periodi di smartworking, le menzioni, i loro avvisi, le preferenze (area, modo, tag in evidenza) e le attività dei
-- report compilati «a settimana intera». Le attività scritte nei giorni restano nel campo «giorni», ma la versione
-- precedente dell'app non le mostra. Chiedere conferma a Edoardo prima di eseguirlo.
-- =====================================================================
begin;

drop function if exists public.team_colleghi();
drop function if exists public.team_preferenze(uuid);
drop function if exists public.team_preferenze_salva(jsonb);
drop function if exists public.team_menzioni_imposta(text, text, uuid[]);
drop function if exists public.team_menzioni(int);
drop function if exists public.team_menzioni_lette();
drop function if exists public._menzioni_sync(text, text, uuid[], text, text, jsonb);
delete from public.notifiche where tipo = 'menzione';

-- notifiche come nella patch 3h
create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  select n.autore is distinct from auth.uid() and case
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;
create or replace function public._notifica_json(n public.notifiche, p_letto bigint) returns jsonb
language sql stable set search_path = public as $$
  select jsonb_build_object('id', n.id, 'at', n.at, 'tipo', n.tipo, 'doc_id', n.doc_id, 'quota', n.quota, 'importo_c', n.importo_c,
    'cliente', n.cliente, 'numero', n.numero, 'voce', n.voce, 'metodo', n.metodo, 'letta', n.id <= p_letto)
$$;

-- report come nella patch 3k
create or replace function public.team_report_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.team_report; u uuid := auth.uid(); v_s date := nullif(p ->> 'settimana', '')::date; v_g jsonb := coalesce(p -> 'giorni', '{}'::jsonb);
  v_stato text := coalesce(nullif(p ->> 'stato', ''), 'bozza'); k text;
begin
  perform public._team_solo();
  if v_s is null or extract(isodow from v_s) <> 1 then raise exception 'TEAM: la settimana parte dal lunedì'; end if;
  if v_stato not in ('bozza','inviato') then raise exception 'TEAM: stato non valido'; end if;
  if jsonb_typeof(v_g) <> 'object' or octet_length(v_g::text) > 200000 then raise exception 'TEAM: contenuto del report non valido o troppo lungo'; end if;
  for k in select jsonb_object_keys(v_g) loop
    if k !~ '^\d{4}-\d{2}-\d{2}$' or k::date < v_s or k::date > v_s + 6 then raise exception 'TEAM: giorno fuori dalla settimana (%)', k; end if;
  end loop;
  insert into public.team_report (user_id, settimana, stato, giorni, sintesi, inviato_il)
  values (u, v_s, v_stato, v_g, left(coalesce(p ->> 'sintesi', ''), 20000), case when v_stato = 'inviato' then now() end)
  on conflict (user_id, settimana) do update set stato = excluded.stato, giorni = excluded.giorni, sintesi = excluded.sintesi,
    inviato_il = case when excluded.stato = 'inviato' then coalesce(public.team_report.inviato_il, now()) else null end, updated_at = now()
  returning * into r;
  return jsonb_build_object('id', r.id, 'stato', r.stato, 'giorni', r.giorni, 'sintesi', r.sintesi, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at);
end $$;

create or replace function public.team_report_get(p_settimana date, p_user uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r public.team_report; v_u uuid := coalesce(p_user, auth.uid()); v_s date := public._team_lunedi(p_settimana);
begin
  perform public._team_solo();
  if v_u is distinct from auth.uid() and not public.is_admin() then raise exception 'TEAM: i report dei colleghi li leggono solo gli amministratori' using errcode = '42501'; end if;
  select * into r from public.team_report where user_id = v_u and settimana = v_s;
  return jsonb_build_object('settimana', v_s, 'user_id', v_u, 'mio', v_u is not distinct from auth.uid(),
    'report', case when r.id is null then null else jsonb_build_object('id', r.id, 'stato', r.stato, 'giorni', r.giorni, 'sintesi', r.sintesi, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at) end,
    'note', coalesce((select jsonb_agg(public._team_nota_json(n) order by n.created_at) from public.team_note n where n.user_id = v_u and n.settimana = v_s), '[]'::jsonb));
end $$;

create or replace function public.team_report_elenco(p_dal date, p_al date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a boolean; u uuid := auth.uid();
begin
  perform public._team_solo(); a := public.is_admin();
  if p_dal is null or p_al is null or p_al < p_dal or p_al - p_dal > 800 then raise exception 'TEAM: periodo non valido'; end if;
  return jsonb_build_object(
    'utenti', coalesce((select jsonb_agg(jsonb_build_object('user_id', x.user_id, 'nome', x.nome, 'cognome', x.cognome, 'email', x.email, 'io', x.user_id = u,
          'prom_on', coalesce(t.prom_on, true), 'prom_giorno', coalesce(t.prom_giorno, 5), 'prom_ora', to_char(coalesce(t.prom_ora, '11:00'::time), 'HH24:MI')) order by x.nome, x.cognome)
        from public.utenti_profilo x left join public.team_utente t on t.user_id = x.user_id
       where x.tipo = 'team' and not x.sospeso and (a or x.user_id = u)), '[]'::jsonb),
    'report', coalesce((select jsonb_agg(jsonb_build_object('user_id', r.user_id, 'settimana', r.settimana, 'stato', r.stato, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at,
          'note', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'nota'),
          'alte', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'nota' and n.priorita = 'alta' and not n.chiusa),
          'segnalazioni', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'segnalazione')) order by r.settimana desc)
        from public.team_report r where r.settimana between public._team_lunedi(p_dal) and p_al and (a or r.user_id = u)), '[]'::jsonb));
end $$;

drop function if exists public._team_cap(jsonb);
drop table if exists public.menzioni;
alter table public.notifiche drop column if exists per, drop column if exists rif;
alter table public.team_report drop constraint if exists team_report_modo_ck;
alter table public.team_report drop column if exists modo, drop column if exists attivita;
alter table public.team_utente drop constraint if exists team_utente_modo_ck;
alter table public.team_utente drop column if exists modo, drop column if exists area, drop column if exists tag_pref;

-- smartworking: via le righe e il terzo tipo; chiusure e Home come nella patch 3k
delete from public.team_chiusure where tipo = 'smartworking';
do $$ declare c record; begin
  for c in select conname from pg_constraint where conrelid = 'public.team_chiusure'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%tipo%' loop
    execute format('alter table public.team_chiusure drop constraint %I', c.conname);
  end loop;
  alter table public.team_chiusure add constraint team_chiusure_tipo_check check (tipo in ('chiusura','festivo'));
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
  if v_tipo not in ('chiusura','festivo') then raise exception 'TEAM: tipo non valido'; end if;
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
    'chiusura', (select jsonb_build_object('dal', c.dal, 'al', c.al, 'titolo', c.titolo, 'tipo', c.tipo) from public.team_chiusure c where c.al >= oggi and c.tipo = 'chiusura' order by c.dal limit 1));
end $$;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and (p.proname like 'team\_%' or p.proname like '\_team\_%') loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
    execute 'grant execute on function ' || f || ' to service_role';
    if f like 'team\_%' or f like 'public.team\_%' then execute 'grant execute on function ' || f || ' to authenticated'; end if;
  end loop;
end $$;

commit;
select 'patch 3l annullata: report, notifiche, preferenze e chiusure come dopo la 3k' as esito;
