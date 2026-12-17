-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3s (app v4.40.3) · 17/12/2026
-- Toglie il controllo delle modifiche in contemporanea (trigger) e la presenza; rimette lp_db_versione a 3r.
-- Le colonne rev, mod_da e mod_at restano (non servono più, non danno fastidio e non contengono dati di lavoro):
-- così il ritorno non cancella nulla. La tabella presenza contiene solo l'ultimo segnale per utente e si toglie.
-- Con l'app v4.40.3 controllo e presenza semplicemente si spengono. SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261217_3s') is null then
    raise exception 'Ritorno 3s: manca la copia di lp_db_versione (backup.funzioni_20261217_3s). Niente modificato.';
  end if;
  if (select count(*) from backup.funzioni_20261217_3s) <> 1 then
    raise exception 'Ritorno 3s: manca la copia di lp_db_versione (backup.funzioni_20261217_3s). Niente modificato.';
  end if;
end $chk$;

-- 1) controllo delle modifiche in contemporanea
drop trigger if exists documenti_rev on public.documenti;
drop trigger if exists clienti_rev on public.clienti;
drop trigger if exists listino_items_rev on public.listino_items;
drop function if exists public._rev_doc();
drop function if exists public._rev_riga();

-- 2) presenza
drop function if exists public.presenza_segnala(text, text);
drop function if exists public.presenza_riepilogo();
drop table if exists public.presenza;
drop function if exists public._rev_chi(uuid);

-- 3) versione com'era (i permessi restano quelli già assegnati)
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261217_3s loop execute r.definizione; end loop;
end $r$;

commit;

-- verifica: tutte le colonne devono essere true
select
  (select (public.lp_db_versione() ->> 'patch')) = '3r'                                                               as versione_3r,
  (select count(*) from pg_trigger where tgname in ('documenti_rev', 'clienti_rev', 'listino_items_rev')) = 0          as trigger_tolti,
  to_regclass('public.presenza') is null                                                                              as presenza_tolta,
  to_regprocedure('public.presenza_segnala(text, text)') is null and to_regprocedure('public._rev_doc()') is null      as funzioni_tolte;
