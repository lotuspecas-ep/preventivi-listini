-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3q (app v4.40) · 17/12/2026
-- Rimette le 9 funzioni com'erano (copia in backup.funzioni_20261217_3q), toglie funzioni e trigger nuovi.
-- Non cancella dati: le righe già scritte nello storico (doc_events) restano e la v4.39 le mostra con il nome tecnico;
-- commenti e richieste sui documenti restano nella tabella team_commenti (con la v4.39 nessuno li vede) e se ne fa una
-- copia in backup.team_commenti_20261217_3q. Le colonne nuove e l'ambito «documento» restano (la v4.39 non li usa).
-- Si tolgono solo gli avvisi «richiesta» e «richiesta_fatta» (con le regole della 3p li vedrebbe tutto il team).
-- Usarlo solo con l'app v4.39.x. SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261217_3q') is null or (select count(*) from backup.funzioni_20261217_3q) <> 9 then
    raise exception 'Ritorno 3q: manca la copia delle 9 funzioni (backup.funzioni_20261217_3q). Niente modificato.';
  end if;
end $chk$;

-- 1) trigger nuovi (prima delle funzioni)
drop trigger if exists documenti_storico on public.documenti;
drop trigger if exists documenti_contabili_guard on public.documenti;
drop trigger if exists incassi_storico on public.incassi;

-- 2) funzioni com'erano
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261217_3q loop execute r.definizione; end loop;
end $r$;

-- 3) copia di commenti e richieste sui documenti
create table if not exists backup.team_commenti_20261217_3q as select * from public.team_commenti where false;
alter table backup.team_commenti_20261217_3q enable row level security;
insert into backup.team_commenti_20261217_3q select * from public.team_commenti where ambito = 'documento' or richiesta_per is not null;

-- 4) avvisi delle richieste
delete from public.notifiche where tipo in ('richiesta', 'richiesta_fatta');

-- 5) funzioni nuove
drop function if exists public.team_richiesta_stato(uuid, text);
drop function if exists public.team_richieste(boolean);
drop function if exists public.doc_commenti_conteggi(text[]);
drop function if exists public._doc_storico();
drop function if exists public._doc_contabili_guard();
drop function if exists public._incassi_storico();
drop function if exists public._storico_chi();
drop function if exists public._team_nome(uuid);

-- 6) permessi come nella 3o (funzioni interne chiuse)
do $g$ declare f text; begin
  foreach f in array array['public._team_elemento(text, text)', 'public._team_elemento_titolo(text, text)', 'public._team_commento_json(public.team_commenti)',
                           'public._team_thread_vede(text, text, uuid)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $g$;

-- verifica: tutte le colonne devono essere true
select
  (select (public.lp_db_versione() ->> 'patch')) = '3p'                                                          as versione_3p,
  pg_get_functiondef('public._team_thread_vede(text, text, uuid)'::regprocedure) not like '%(3q)%'               as conversazioni_come_3o,
  pg_get_functiondef('public.list_doc_events(text)'::regprocedure) not like '%(3q)%'                             as storico_come_prima,
  pg_get_functiondef('public._notifica_vede(public.notifiche)'::regprocedure) like '%(3p)%'                      as avvisi_come_3p,
  to_regprocedure('public.team_richiesta_stato(uuid, text)') is null and to_regprocedure('public._doc_storico()') is null as funzioni_tolte,
  (select count(*) from pg_trigger where tgname in ('documenti_storico', 'documenti_contabili_guard', 'incassi_storico')) = 0 as trigger_tolti;

commit;
