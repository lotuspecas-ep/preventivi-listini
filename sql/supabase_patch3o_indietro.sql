-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3o (app v4.37) · 16/12/2026
-- Rimette le funzioni com'erano (copia in backup.funzioni_20261216_3o) e la regola dei file della patch 3m.
-- Non cancella dati: commenti, testi formattati delle note, gruppi delle richieste e menzioni nei commenti
-- vanno nello schema backup (tabelle *_20261216_3o). Le attività dei report tengono i campi nuovi: la v4.36 li ignora.
-- Usarlo solo con l'app v4.36.x. SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261216_3o') is null or (select count(*) from backup.funzioni_20261216_3o) <> 9 then
    raise exception 'Ritorno 3o: manca la copia delle 9 funzioni (backup.funzioni_20261216_3o). Niente modificato.';
  end if;
end $chk$;

-- 1) funzioni com'erano
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261216_3o loop execute r.definizione; end loop;
end $r$;
revoke all on function public._team_cap(jsonb) from public, anon, authenticated;

-- 2) dati nuovi nello schema backup
create table if not exists backup.team_commenti_20261216_3o as select * from public.team_commenti where false;
insert into backup.team_commenti_20261216_3o select * from public.team_commenti c where not exists (select 1 from backup.team_commenti_20261216_3o b where b.id = c.id);
create table if not exists backup.team_note_testo_h_20261216_3o as select id, testo_h from public.team_note where false;
insert into backup.team_note_testo_h_20261216_3o select id, testo_h from public.team_note n where testo_h <> '' and not exists (select 1 from backup.team_note_testo_h_20261216_3o b where b.id = n.id);
create table if not exists backup.team_voci_gruppo_20261216_3o as select id, gruppo from public.team_voci where false;
insert into backup.team_voci_gruppo_20261216_3o select id, gruppo from public.team_voci v where gruppo is not null and not exists (select 1 from backup.team_voci_gruppo_20261216_3o b where b.id = v.id);
create table if not exists backup.menzioni_commento_20261216_3o as select * from public.menzioni where false;
insert into backup.menzioni_commento_20261216_3o select * from public.menzioni m where m.ambito = 'commento' and not exists (select 1 from backup.menzioni_commento_20261216_3o b where b.id = m.id);

-- 3) avvisi dei commenti e menzioni nei commenti (con la 3m li vedrebbe tutto il team)
delete from public.notifiche where tipo = 'commento';
delete from public.notifiche where tipo = 'menzione' and rif in (select m.id::text from public.menzioni m where m.ambito = 'commento');
delete from public.menzioni where ambito = 'commento';
alter table public.menzioni drop constraint if exists menzioni_ambito_check;
alter table public.menzioni add constraint menzioni_ambito_check check (ambito in ('report','nota','segnalazione','voce'));

-- 4) file: regola della patch 3m
drop policy if exists team_file_read on storage.objects;
create policy team_file_read on storage.objects for select to authenticated
  using (bucket_id = 'team' and (select public.is_staff()) and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.is_admin())));

-- 5) funzioni e tabella nuove
drop function if exists public.team_commenti(text, text);
drop function if exists public.team_commenti_conteggi(text, text[]);
drop function if exists public.team_commento_salva(jsonb);
drop function if exists public.team_commento_elimina(uuid);
drop function if exists public.team_gruppo_decidi(uuid, boolean, text);
drop function if exists public._team_file_vede(text);
drop function if exists public._team_commento_json(public.team_commenti);
drop function if exists public._team_elemento_titolo(text, text);
drop function if exists public._team_thread_vede(text, text, uuid);
drop function if exists public._team_elemento(text, text);
drop function if exists public._team_cap_unisci(jsonb, jsonb);
drop function if exists public._team_html(text);
drop table if exists public.team_commenti;
alter table public.team_note drop column if exists testo_h;
drop index if exists public.team_voci_gruppo;
alter table public.team_voci drop column if exists gruppo;

commit;

-- Verifica (attese: tutte true)
select
  to_regclass('public.team_commenti') is null                                                                                             as commenti_tolti,
  not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'team_note' and column_name = 'testo_h') as nota_come_prima,
  pg_get_functiondef('public._team_cap(jsonb)'::regprocedure) not like '%(3o)%'                                                           as attivita_come_prima,
  pg_get_functiondef('public._notifica_vede(public.notifiche)'::regprocedure) like '%(3m)%'                                               as avvisi_3m,
  exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'team_file_read' and qual not like '%_team_file_vede%') as file_3m,
  to_regclass('backup.team_commenti_20261216_3o') is not null                                                                             as commenti_in_backup;
