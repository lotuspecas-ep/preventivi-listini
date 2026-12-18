-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3w (app v4.42) · 18/12/2026
-- Rimette pagamento_quota_prepara (3e), pagamento_quota_incassa e pagamento_quota_link (3b), _notifica_vede (3q) e lp_db_versione (3v) dalle copie
-- in backup.funzioni_20261218_3w e toglie pagamento_spa_quota_prepara. Il vincolo di pagamenti_quote torna a 0–199 solo se
-- non ci sono link dei servizi (quote 900–999): altrimenti resta, con un avviso, per non perdere dati.
-- Con l'app v4.42 i link Stripe dei servizi e l'anticipo a rate con le rate automatiche tornano non disponibili.
-- SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261218_3w') is null then
    raise exception 'Ritorno 3w: manca la copia delle funzioni (backup.funzioni_20261218_3w). Niente modificato.'; end if;
  if (select count(*) from backup.funzioni_20261218_3w) <> 5 then
    raise exception 'Ritorno 3w: la copia delle funzioni non è completa (backup.funzioni_20261218_3w). Niente modificato.'; end if;
end $chk$;

-- funzioni com'erano (i permessi restano quelli già assegnati)
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261218_3w loop execute r.definizione; end loop;
end $r$;

drop function if exists public.pagamento_spa_quota_prepara(text, integer, text, date, bigint, bigint, bigint);

do $ck$ begin
  if exists (select 1 from public.pagamenti_quote where quota >= 900) then
    raise notice 'Ritorno 3w: ci sono link dei servizi (quote 900–999), il vincolo resta quello della 3w.';
  else
    alter table public.pagamenti_quote drop constraint if exists pagamenti_quote_ck;
    alter table public.pagamenti_quote add constraint pagamenti_quote_ck check (
      stato in ('da_pagare','link_aperto','in_elaborazione','pagato','fallito','rimborsato','contestato','annullato')
      and quota between 0 and 199 and importo_c > 0 and coperto_c >= importo_c and totale_c >= coperto_c
      and token ~ '^[0-9a-f]{48}$');
  end if;
end $ck$;

commit;

-- verifica: tutte le colonne devono essere true
select
  (select (public.lp_db_versione() ->> 'patch')) = '3v'                                                                         as versione_3v,
  pg_get_functiondef('public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)'::regprocedure) not like '%(3w)%'
    and pg_get_functiondef('public.pagamento_quota_incassa(text, integer, bigint, date, text, text)'::regprocedure) not like '%(3w)%'
    and pg_get_functiondef('public.pagamento_quota_link(text, text)'::regprocedure) not like '%(3w)%'
    and pg_get_functiondef('public._notifica_vede(public.notifiche)'::regprocedure) not like '%(3w)%'                          as funzioni_come_prima,
  to_regprocedure('public.pagamento_spa_quota_prepara(text, integer, text, date, bigint, bigint, bigint)') is null               as link_servizi_tolto;
