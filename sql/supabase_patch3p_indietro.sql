-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3p (app v4.38) · 16/12/2026
-- Rimette le 6 funzioni com'erano (copia in backup.funzioni_20261216_3p), toglie funzioni e trigger nuovi.
-- Non cancella dati: canoni adeguati e sospensioni restano nella tabella rinnovi (colonne della 3n, la v4.37 non le
-- usa) e se ne fa una copia in backup.rinnovi_20261216_3p; le traduzioni restano nelle attività dei report (la v4.37 le
-- ignora). Si tolgono solo gli avvisi «sospensione» (con le regole della 3o li vedrebbe tutto il team).
-- Usarlo solo con l'app v4.37.x. SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261216_3p') is null or (select count(*) from backup.funzioni_20261216_3p) <> 6 then
    raise exception 'Ritorno 3p: manca la copia delle 6 funzioni (backup.funzioni_20261216_3p). Niente modificato.';
  end if;
end $chk$;

-- 1) funzioni com'erano
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261216_3p loop execute r.definizione; end loop;
end $r$;
revoke all on function public._team_cap(jsonb) from public, anon, authenticated;

-- 2) copia dei dati nuovi
create table if not exists backup.rinnovi_20261216_3p as select doc_id, canoni, sospensione, eventi, now() as at from public.rinnovi where false;
alter table backup.rinnovi_20261216_3p enable row level security;
insert into backup.rinnovi_20261216_3p select doc_id, canoni, sospensione, eventi, now() from public.rinnovi
 where jsonb_array_length(coalesce(canoni, '[]'::jsonb)) > 0 or sospensione is not null;

-- 3) avvisi della sospensione
delete from public.notifiche where tipo = 'sospensione';

-- 4) trigger e funzioni nuove
drop trigger if exists sosp_pagamenti on public.pagamenti;
drop trigger if exists sosp_incassi on public.incassi;
drop function if exists public.sosp_verifica_tr();
drop function if exists public._sosp_verifica(text);
drop function if exists public.rinnovo_sospensione(text, text, jsonb);
drop function if exists public.rinnovo_istat_annulla(text, date, text);
drop function if exists public.rinnovo_istat(text, date, numeric, date, text);
drop function if exists public._sf_doc(text);
drop function if exists public._team_tr_unisci(jsonb, jsonb);
drop function if exists public.lp_db_versione();

-- verifica: tutte le colonne devono essere true
select
  pg_get_functiondef('public._team_cap(jsonb)'::regprocedure) not like '%(3p)%'                                as attivita_come_3o,
  pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) not like '%sospensione%'           as portale_come_3n,
  pg_get_functiondef('public._coperture_doc(text, text)'::regprocedure) not like '%sospesa%'                   as tecnico_come_3n,
  to_regprocedure('public.rinnovo_istat(text, date, numeric, date, text)') is null
    and to_regprocedure('public.rinnovo_sospensione(text, text, jsonb)') is null
    and to_regprocedure('public.lp_db_versione()') is null                                                     as funzioni_tolte,
  (select count(*) from pg_trigger where tgname in ('sosp_pagamenti', 'sosp_incassi')) = 0                      as trigger_tolti;

commit;
