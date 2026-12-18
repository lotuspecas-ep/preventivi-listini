-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3t (app v4.40.6) · 18/12/2026
-- Toglie portale_link_firma e rimette lp_db_versione a 3s. I link del portale creati dopo la firma restano
-- (sono normali link del portale: il team li gestisce o li disattiva dalla scheda). Con l'app v4.40.6 il riquadro
-- dell'area clienti dopo la firma semplicemente non compare. SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261218_3t') is null then
    raise exception 'Ritorno 3t: manca la copia di lp_db_versione (backup.funzioni_20261218_3t). Niente modificato.';
  end if;
  if (select count(*) from backup.funzioni_20261218_3t) <> 1 then
    raise exception 'Ritorno 3t: manca la copia di lp_db_versione (backup.funzioni_20261218_3t). Niente modificato.';
  end if;
end $chk$;

drop function if exists public.portale_link_firma(text, text);

-- versione com'era (i permessi restano quelli già assegnati)
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261218_3t loop execute r.definizione; end loop;
end $r$;

commit;

-- verifica: tutte le colonne devono essere true
select
  (select (public.lp_db_versione() ->> 'patch')) = '3s'                       as versione_3s,
  to_regprocedure('public.portale_link_firma(text, text)') is null            as funzione_tolta;
