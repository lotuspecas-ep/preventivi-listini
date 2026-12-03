-- =====================================================================
-- Copia Commissioni · patch 2r · Sicurezza (audit del 03/12/2026, passo 1)
-- richiede la 2q · idempotente (si può rieseguire) · nessun dato esistente modificato
--
-- 1) impostazioni : lettura solo per il team (prima: qualsiasi utente autenticato).
--                   L'app la legge solo per il team; partner e rivenditori non la usano.
-- 2) permessi     : anon e authenticated perdono TRUNCATE, REFERENCES e TRIGGER sulle
--                   tabelle pubbliche. TRUNCATE ignora la RLS; l'app non li usa.
-- 3) audit_log    : chi, quando, prima e dopo per clienti, fatture, incassi, utenti_profilo,
--                   partner_utenti, impostazioni, listino_sconti. Negli aggiornamenti
--                   solo i campi cambiati. Lettura: solo amministratori.
--                   documenti e listino_items hanno già doc_events e listino_log.
-- 4) monitor      : schema non esposto alle API con la vista segnali, da guardare ogni
--                   settimana: SQL Editor → select * from monitor.segnali;
-- 5) conservazione: funzione _conservazione() e job pg_cron settimanale (domenica 03:30 UTC).
--                   Bozze ferme da 12 mesi; offerte emesse e mai firmate ferme da 24 mesi
--                   (con i loro eventi); registro utenti oltre 12 mesi; audit_log oltre 24 mesi.
--                   Mai toccati: documenti firmati, documenti con pagamenti, incassi o fatture.
--                   Ogni esecuzione lascia una riga 'conservazione' in audit_log.
--                   I file in Storage dei documenti cancellati restano: li segnala monitor.segnali.
-- Allegati: la policy di lettura esiste già (allegati_read: proprietario, team, membri).
--           Il bucket resta pubblico fino al passo 3 (dopo la v4.11 con i link firmati).
-- =====================================================================

do $guard$
begin
  if to_regclass('public.fatture') is null then raise exception 'Patch 2r: applicare prima la patch 2q.'; end if;
  if to_regprocedure('public.is_team()') is null or to_regprocedure('public.is_admin()') is null then
    raise exception 'Patch 2r: mancano is_team() e is_admin() (patch 2l).'; end if;
end
$guard$;

-- 1) IMPOSTAZIONI: lettura solo team -----------------------------------------
drop policy if exists impostazioni_lettura on public.impostazioni;
create policy impostazioni_lettura on public.impostazioni for select to authenticated
  using (public.is_team());
revoke all on public.impostazioni from anon;

-- 2) PERMESSI che la RLS non copre ------------------------------------------
do $perm$
declare t text;
begin
  for t in select c.relname from pg_class c
            where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p') loop
    execute format('revoke truncate, references, trigger on public.%I from anon, authenticated', t);
  end loop;
end
$perm$;

-- 3) AUDIT_LOG ----------------------------------------------------------------
create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  tabella     text not null,
  operazione  text not null,          -- insert | update | delete | pulizia
  riga_id     text,                   -- chiave della riga (più colonne separate da |)
  utente      uuid,                   -- auth.uid(); vuoto per SQL Editor, cron, funzioni di servizio
  email       text,
  ruolo       text,                   -- authenticated | service_role | utente del database
  prima       jsonb,                  -- update: solo i campi cambiati
  dopo        jsonb
);
create index if not exists audit_log_at_idx   on public.audit_log (at);
create index if not exists audit_log_riga_idx on public.audit_log (tabella, riga_id);
alter table public.audit_log enable row level security;
revoke all on public.audit_log from anon, authenticated;
grant select on public.audit_log to authenticated;
drop policy if exists audit_admin on public.audit_log;
create policy audit_admin on public.audit_log for select to authenticated using (public.is_admin());

create or replace function public._audit() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  n jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  r jsonb := coalesce(n, o);
  p jsonb := o;
  d jsonb := n;
  k text  := '';
  i int;
  tecnici constant text[] := array['updated_at', 'updated_email', 'updated_by'];
  claims jsonb := auth.jwt();
begin
  for i in 0 .. tg_nargs - 1 loop
    k := k || case when i > 0 then '|' else '' end || coalesce(r ->> tg_argv[i], '');
  end loop;
  if tg_op = 'UPDATE' then
    select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb) into p
      from jsonb_each(o) e where (n -> e.key) is distinct from e.value;
    select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb) into d
      from jsonb_each(n) e where (o -> e.key) is distinct from e.value;
    if (p - tecnici) = '{}'::jsonb and (d - tecnici) = '{}'::jsonb then return null; end if;
  end if;
  insert into public.audit_log (tabella, operazione, riga_id, utente, email, ruolo, prima, dopo)
  values (tg_table_name, lower(tg_op), nullif(k, ''), auth.uid(),
          claims ->> 'email', coalesce(claims ->> 'role', session_user::text), p, d);
  return null;
end $$;
revoke all on function public._audit() from public, anon, authenticated;

do $trg$
declare t record;
begin
  for t in select * from (values
      ('clienti', array['id']), ('fatture', array['id']), ('incassi', array['doc_id']),
      ('utenti_profilo', array['user_id']), ('partner_utenti', array['email']),
      ('impostazioni', array['chiave']), ('listino_sconti', array['cat', 'gruppo', 'livello'])
    ) v(tab, chiave) loop
    if to_regclass('public.' || t.tab) is null then
      raise notice 'Patch 2r: tabella % assente, nessuna traccia', t.tab; continue; end if;
    execute format('drop trigger if exists audit_tg on public.%I', t.tab);
    execute format('create trigger audit_tg after insert or update or delete on public.%I '
                   'for each row execute function public._audit(%s)',
                   t.tab, (select string_agg(quote_literal(c), ', ') from unnest(t.chiave) c));
  end loop;
end
$trg$;

-- 4) MONITOR ------------------------------------------------------------------
create schema if not exists monitor;
revoke all on schema monitor from public, anon, authenticated;

create or replace view monitor.segnali as
select * from (
  select 'nuovo account'::text as segnale, u.email::text as dettaglio, u.created_at as quando
    from auth.users u where u.created_at > now() - interval '7 days'
  union all
  select 'link di firma bloccato (5 PIN errati)', coalesce(d.numero, s.doc_id), s.created_at
    from public.doc_shares s left join public.documenti d on d.id = s.doc_id where s.attempts >= 5
  union all
  select 'pagamento contestato', coalesce(d.numero, e.doc_id), e.at
    from public.doc_events e left join public.documenti d on d.id = e.doc_id
   where e.action = 'pagamento_contestato' and e.at > now() - interval '30 days'
  union all
  select 'permessi: ' || ue.azione, coalesce(p.email, ue.user_id::text) || coalesce(' · da ' || ue.da, ''), ue.at
    from public.utenti_eventi ue left join public.utenti_profilo p on p.user_id = ue.user_id
   where ue.at > now() - interval '7 days' and ue.azione not in ('guida_vista', 'profilo_aggiornato')
  union all
  select 'impostazioni modificate', a.riga_id || coalesce(' · ' || a.email, ''), a.at
    from public.audit_log a where a.tabella = 'impostazioni' and a.at > now() - interval '30 days'
  union all
  select 'cancellato da ' || a.tabella, a.riga_id || coalesce(' · ' || a.email, ' · ' || a.ruolo), a.at
    from public.audit_log a
   where a.operazione = 'delete' and a.tabella in ('clienti', 'fatture', 'incassi', 'utenti_profilo', 'partner_utenti')
     and a.at > now() - interval '7 days'
  union all
  select 'pulizia conservazione', a.dopo::text, a.at
    from public.audit_log a where a.operazione = 'pulizia' and a.at > now() - interval '8 days'
  union all
  select 'file senza documento (' || o.bucket_id || ')', o.name, o.created_at
    from storage.objects o
   where o.bucket_id in ('allegati', 'firmati')
     and not exists (select 1 from public.documenti d where d.id = split_part(o.name, '/', 1))
) x
order by quando desc nulls last;
revoke all on all tables in schema monitor from public, anon, authenticated;

-- 5) CONSERVAZIONE --------------------------------------------------------------
create or replace function public._conservazione() returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb; nu int; na int;
begin
  with del as (
    delete from public.documenti d
     where ((d.status = 'bozza'  and d.updated_at < now() - interval '12 months')
         or (d.status = 'emesso' and d.updated_at < now() - interval '24 months'))
       and not exists (select 1 from public.pagamenti x where x.doc_id = d.id)
       and not exists (select 1 from public.incassi   x where x.doc_id = d.id)
       and not exists (select 1 from public.fatture   x where x.doc_id = d.id)
    returning d.id, d.numero, d.status),
  ev as (delete from public.doc_events e using del where e.doc_id = del.id returning e.id)
  select jsonb_build_object(
           'bozze',   count(*) filter (where status = 'bozza'),
           'emessi',  count(*) filter (where status = 'emesso'),
           'numeri',  coalesce(jsonb_agg(coalesce(numero, id)), '[]'::jsonb),
           'eventi',  (select count(*) from ev))
    into r from del;
  delete from public.utenti_eventi where at < now() - interval '12 months';
  get diagnostics nu = row_count;
  delete from public.audit_log where at < now() - interval '24 months';
  get diagnostics na = row_count;
  r := r || jsonb_build_object('registro_utenti', nu, 'audit_log', na);
  insert into public.audit_log (tabella, operazione, ruolo, dopo)
  values ('conservazione', 'pulizia', session_user::text, r);
  return r;
end $$;
revoke all on function public._conservazione() from public, anon, authenticated;

-- job settimanale; anche lo storico di pg_cron si tiene per 90 giorni
do $cron$
begin
  if not exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    raise notice 'Patch 2r: pg_cron non disponibile, job non creato'; return; end if;
  -- solo la prima volta: su Supabase ripetere create extension rilancia i permessi e fallisce
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    create extension pg_cron with schema pg_catalog;
    grant usage on schema cron to postgres;
    grant all privileges on all tables in schema cron to postgres;
  end if;
  perform cron.schedule('lp-conservazione', '30 3 * * 0',
    $job$select public._conservazione(); delete from cron.job_run_details where end_time < now() - interval '90 days';$job$);
end
$cron$;

-- VERIFICA (sola lettura): deve restituire una riga con tutti i controlli a true
select
  (select qual from pg_policies where schemaname = 'public' and tablename = 'impostazioni'
     and policyname = 'impostazioni_lettura') = 'is_team()'                              as impostazioni_solo_team,
  not has_table_privilege('anon', 'public.impostazioni', 'select')                        as anon_no_impostazioni,
  not has_table_privilege('authenticated', 'public.documenti', 'truncate')                as no_truncate,
  (select relrowsecurity from pg_class where oid = 'public.audit_log'::regclass)          as audit_rls,
  not has_table_privilege('anon', 'public.audit_log', 'select')                           as anon_no_audit,
  (select count(*) from pg_trigger where tgname = 'audit_tg' and not tgisinternal) = 7    as audit_7_trigger,
  not has_schema_privilege('authenticated', 'monitor', 'usage')                           as monitor_chiuso,
  not has_function_privilege('authenticated', 'public._conservazione()', 'execute')       as pulizia_chiusa,
  exists (select 1 from pg_policies where schemaname = 'storage' and policyname = 'allegati_read') as allegati_policy,
  (select public from storage.buckets where id = 'allegati')                              as allegati_ancora_pubblico,
  coalesce((select count(*) from pg_namespace where nspname = 'cron'), 0) = 1             as cron_installato;
