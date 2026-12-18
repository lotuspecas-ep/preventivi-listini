-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3u (app v4.41) · 18/12/2026
-- Rimette sign_shared_doc com'era (2j) e lp_db_versione a 3t, dalle copie in backup.funzioni_20261218_3u.
-- Le firme e i link del portale creati nel frattempo restano. Con l'app v4.41 il riquadro dell'area clienti dopo la firma
-- torna a non comparire (come prima della 3u). SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261218_3u') is null then
    raise exception 'Ritorno 3u: manca la copia delle funzioni (backup.funzioni_20261218_3u). Niente modificato.';
  end if;
  if (select count(*) from backup.funzioni_20261218_3u) <> 2 then
    raise exception 'Ritorno 3u: la copia delle funzioni non è completa (backup.funzioni_20261218_3u). Niente modificato.';
  end if;
end $chk$;

-- funzioni com'erano (i permessi restano quelli già assegnati)
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261218_3u loop execute r.definizione; end loop;
end $r$;

commit;

-- verifica: tutte le colonne devono essere true
select
  (select (public.lp_db_versione() ->> 'patch')) = '3t'                                                         as versione_3t,
  md5(replace((select prosrc from pg_proc where oid = 'public.sign_shared_doc(text, text, text, jsonb, text)'::regprocedure), E'\r\n', E'\n'))
    = '97f9484ecfcd65585e5bf4ce549f2776'                                                                         as firma_come_2j;
