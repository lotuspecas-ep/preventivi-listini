-- =====================================================================
-- Copia Commissioni · patch 3s · Modifiche in contemporanea e collegati adesso (app v4.40.3) · 17/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3s_indietro.sql
--
-- Perché (decisioni del 17/12/2026):
--   - Se due persone modificano la stessa bozza, la stessa scheda cliente o lo stesso prodotto del listino,
--     oggi vince l'ultimo che salva e il lavoro dell'altro si perde senza avviso. Ora il secondo salvataggio si ferma
--     e l'app chiede cosa fare (aprire la versione dell'altro, salvare la propria come copia, sovrascrivere).
--   - Chi apre una bozza vede se un collega del team ce l'ha aperta in quel momento.
--   - Il SuperAdmin vede quante persone sono collegate e con quale versione dell'app, senza nomi.
--
-- Cosa cambia:
--   1) documenti, clienti, listino_items: colonne rev (numero di salvataggi), mod_da, mod_at, scritte solo dal database.
--      L'app manda il rev che aveva all'apertura: se nel frattempo qualcuno ha salvato, la scrittura si ferma con
--      «CONFLITTO». Chi non manda rev (funzioni del database, webhook, versioni precedenti dell'app) passa come prima.
--      Ordini, preventivi e richieste: il controllo vale solo per le bozze (emessi e firmati li protegge già l'impronta).
--   2) presenza: una riga per utente con l'ora dell'ultimo segnale, la bozza aperta e la versione dell'app.
--      Si sovrascrive a ogni segnale: nessuno storico. Si legge solo con le funzioni:
--      presenza_segnala (i colleghi del team sulla stessa bozza) e presenza_riepilogo (solo SuperAdmin: numeri, nessun nome).
--   3) lp_db_versione: 3s.
--   Copia delle funzioni sostituite in backup.funzioni_20261217_3s.
-- Niente cambia per i dati, le impronte, i link e i pagamenti.
-- Si ferma se manca la patch 3r: niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
begin
  if to_regprocedure('public.lp_db_versione()') is null or coalesce(public.lp_db_versione() ->> 'patch', '') < '3r' then
    raise exception 'Patch 3s: serve la patch 3r. Niente modificato.'; end if;
  if to_regprocedure('public.is_super()') is null or to_regprocedure('public.is_team()') is null then
    raise exception 'Patch 3s: mancano is_super o is_team (3m). Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261217_3s (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261217_3s enable row level security;
insert into backup.funzioni_20261217_3s (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid = 'public.lp_db_versione()'::regprocedure
on conflict (nome) do nothing;

-- 1) versione della riga ---------------------------------------------------------------------------------------
alter table public.documenti     add column if not exists rev bigint not null default 0;
alter table public.documenti     add column if not exists mod_da uuid;
alter table public.documenti     add column if not exists mod_at timestamptz;
alter table public.clienti       add column if not exists rev bigint not null default 0;
alter table public.clienti       add column if not exists mod_da uuid;
alter table public.clienti       add column if not exists mod_at timestamptz;
alter table public.listino_items add column if not exists rev bigint not null default 0;
alter table public.listino_items add column if not exists mod_da uuid;
alter table public.listino_items add column if not exists mod_at timestamptz;

-- nome di chi ha salvato per ultimo (per il messaggio del conflitto)
create or replace function public._rev_chi(p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  /* (3s) */
  select coalesce((select nullif(trim(coalesce(u.nome, '') || ' ' || coalesce(u.cognome, '')), '') from public.utenti_profilo u where u.user_id = p_user), '')
$$;

-- schede cliente e prodotti del listino
create or replace function public._rev_riga() returns trigger
language plpgsql security definer set search_path = public as $$
/* (3s) rev lo scrive solo il database. In modifica: se l'app manda un rev diverso da quello registrato,
   qualcuno ha salvato dopo che la scheda è stata aperta → CONFLITTO con nome e ora dell'ultimo salvataggio. */
begin
  if tg_op = 'INSERT' then
    new.rev := 0; new.mod_da := auth.uid(); new.mod_at := now(); return new;
  end if;
  if new.rev is distinct from old.rev then
    raise exception 'CONFLITTO' using
      detail = jsonb_build_object('chi', public._rev_chi(old.mod_da), 'at', old.mod_at, 'rev', old.rev)::text,
      hint = 'Ricarica la scheda, oppure salva di nuovo per sovrascrivere.';
  end if;
  new.rev := old.rev + 1; new.mod_da := auth.uid(); new.mod_at := now();
  return new;
end $$;

-- ordini, preventivi e richieste: il controllo vale per le bozze
create or replace function public._rev_doc() returns trigger
language plpgsql security definer set search_path = public as $$
/* (3s) come _rev_riga; per i documenti non in bozza nessun controllo (il contenuto lo blocca l'impronta,
   e firme, pagamenti e stati li scrivono anche le funzioni del database). */
begin
  if tg_op = 'INSERT' then
    new.rev := 0; new.mod_da := auth.uid(); new.mod_at := now(); return new;
  end if;
  if new.rev is distinct from old.rev and old.status = 'bozza' then
    raise exception 'CONFLITTO' using
      detail = jsonb_build_object('chi', public._rev_chi(old.mod_da), 'at', old.mod_at, 'rev', old.rev)::text,
      hint = 'Ricarica il documento, salvalo come copia oppure salva di nuovo per sovrascrivere.';
  end if;
  new.rev := old.rev + 1; new.mod_da := auth.uid(); new.mod_at := now();
  return new;
end $$;

drop trigger if exists documenti_rev on public.documenti;
create trigger documenti_rev before insert or update on public.documenti for each row execute function public._rev_doc();
drop trigger if exists clienti_rev on public.clienti;
create trigger clienti_rev before insert or update on public.clienti for each row execute function public._rev_riga();
drop trigger if exists listino_items_rev on public.listino_items;
create trigger listino_items_rev before insert or update on public.listino_items for each row execute function public._rev_riga();

-- 2) presenza ---------------------------------------------------------------------------------------------------
create table if not exists public.presenza (
  user_id  uuid primary key,
  at       timestamptz not null default now(),
  doc_id   text,
  doc_dal  timestamptz,
  versione text not null default ''
);
alter table public.presenza enable row level security;
revoke all on public.presenza from public, anon, authenticated;
grant select, insert, update, delete on public.presenza to service_role;

create or replace function public.presenza_segnala(p_doc text default null, p_versione text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3s) segnale ogni minuto con la scheda visibile; una riga per utente, sovrascritta (nessuno storico).
   p_doc: la bozza aperta nell'editor. Risposta: i colleghi del team con la stessa bozza aperta negli ultimi 3 minuti. */
declare v_doc text := nullif(left(coalesce(p_doc, ''), 80), ''); r jsonb;
begin
  if auth.uid() is null then raise exception 'ACCESSO: serve l''accesso'; end if;
  insert into public.presenza as x (user_id, at, doc_id, doc_dal, versione)
  values (auth.uid(), now(), v_doc, case when v_doc is not null then now() end, left(coalesce(p_versione, ''), 20))
  on conflict (user_id) do update set
    at = now(), versione = excluded.versione,
    doc_dal = case when excluded.doc_id is null then null when x.doc_id is distinct from excluded.doc_id then now() else x.doc_dal end,
    doc_id = excluded.doc_id;
  if v_doc is null or not public.is_team() then return jsonb_build_object('altri', '[]'::jsonb); end if;
  select coalesce(jsonb_agg(jsonb_build_object('nome', public._rev_chi(p.user_id), 'dal', p.doc_dal) order by p.doc_dal), '[]'::jsonb) into r
    from public.presenza p join public.utenti_profilo u on u.user_id = p.user_id
   where p.doc_id = v_doc and p.user_id <> auth.uid() and p.at > now() - interval '3 minutes' and u.tipo = 'team' and not u.sospeso;
  return jsonb_build_object('altri', r);
end $$;

create or replace function public.presenza_riepilogo() returns jsonb
language plpgsql stable security definer set search_path = public as $$
/* (3s) solo SuperAdmin: quante persone sono collegate adesso (segnale negli ultimi 3 minuti) e con quale versione. Nessun nome. */
declare r jsonb;
begin
  if not public.is_super() then raise exception 'ACCESSO: riservato al SuperAdmin'; end if;
  select jsonb_build_object(
      'team', count(*) filter (where u.tipo = 'team'),
      'partner', count(*) filter (where u.tipo is distinct from 'team'),
      'versioni', coalesce((select jsonb_object_agg(v, n) from (
          select coalesce(nullif(p2.versione, ''), '?') v, count(*) n from public.presenza p2
           where p2.at > now() - interval '3 minutes' group by 1) z), '{}'::jsonb),
      'at', now())
    into r
    from public.presenza p left join public.utenti_profilo u on u.user_id = p.user_id
   where p.at > now() - interval '3 minutes';
  return r;
end $$;

-- 3) versione ---------------------------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3s) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3s')
$$;

-- 4) permessi ---------------------------------------------------------------------------------------------
revoke all on function public._rev_chi(uuid), public._rev_riga(), public._rev_doc() from public, anon, authenticated;
revoke all on function public.presenza_segnala(text, text), public.presenza_riepilogo() from public, anon;
grant execute on function public.presenza_segnala(text, text), public.presenza_riepilogo() to authenticated;
revoke all on function public.lp_db_versione() from public, anon;
grant execute on function public.lp_db_versione() to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  (select (public.lp_db_versione() ->> 'patch')) = '3s'                                                                  as versione,
  (select count(*) from information_schema.columns where table_schema = 'public' and column_name in ('rev', 'mod_da', 'mod_at')
     and table_name in ('documenti', 'clienti', 'listino_items')) = 9                                                     as colonne_9,
  (select count(*) from pg_trigger where tgname in ('documenti_rev', 'clienti_rev', 'listino_items_rev') and not tgisinternal) = 3 as trigger_3,
  to_regclass('public.presenza') is not null and not has_table_privilege('authenticated', 'public.presenza', 'select')     as presenza_chiusa,
  has_function_privilege('authenticated', 'public.presenza_segnala(text, text)', 'execute')
    and not has_function_privilege('anon', 'public.presenza_segnala(text, text)', 'execute')                              as segnala_utenti,
  not has_function_privilege('anon', 'public.presenza_riepilogo()', 'execute')                                            as riepilogo_chiuso_anon,
  (select count(*) from backup.funzioni_20261217_3s) = 1                                                                  as copia_1_funzione;
