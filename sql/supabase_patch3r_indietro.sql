-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3r (app v4.40.2) · 17/12/2026
-- Rimette portale_apri e lp_db_versione com'erano (copia in backup.funzioni_20261217_3r) e toglie portale_doc_ids_firma.
-- Non tocca dati: link con PIN, documenti e storico restano come sono. Il portale torna a mostrare solo i documenti firmati.
-- Con l'app v4.40.2 il riquadro «Da firmare» semplicemente non compare. SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261217_3r') is null then
    raise exception 'Ritorno 3r: manca la copia delle 2 funzioni (backup.funzioni_20261217_3r). Niente modificato.';
  end if;
  if (select count(*) from backup.funzioni_20261217_3r) <> 2 then
    raise exception 'Ritorno 3r: manca la copia delle 2 funzioni (backup.funzioni_20261217_3r). Niente modificato.';
  end if;
end $chk$;

-- 1) funzioni com'erano (i permessi restano quelli già assegnati)
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261217_3r loop execute r.definizione; end loop;
end $r$;

-- 2) funzione nuova
drop function if exists public.portale_doc_ids_firma(text, text);

commit;

-- verifica: tutte le colonne devono essere true
select
  (select (public.lp_db_versione() ->> 'patch')) = '3q'                                                   as versione_3q,
  pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) not like '%(3r)%'             as portale_come_3p,
  to_regprocedure('public.portale_doc_ids_firma(text, text)') is null                                     as funzione_tolta,
  not has_function_privilege('authenticated', 'public.portale_apri(text, text, text)', 'execute')         as portale_chiuso_utenti;
