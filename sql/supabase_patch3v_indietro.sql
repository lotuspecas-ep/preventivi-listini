-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3v (app v4.41.1) · 18/12/2026
-- Rimette portale_apri (3r) e lp_db_versione (3u) dalle copie in backup.funzioni_20261218_3v e toglie
-- pagamento_registra_spa e pagamento_spa_riapri. Le colonne incassi.spa e fatture.parte si tolgono solo se vuote
-- (nessun pagamento dei servizi registrato, nessuna fattura dei servizi): altrimenti restano, con un avviso,
-- per non perdere dati. Con l'app v4.41.1 gli incassi dei servizi tornano non registrabili. SQL Editor → incolla tutto → Run.
-- =====================================================================

begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261218_3v') is null then
    raise exception 'Ritorno 3v: manca la copia delle funzioni (backup.funzioni_20261218_3v). Niente modificato.'; end if;
  if (select count(*) from backup.funzioni_20261218_3v) <> 2 then
    raise exception 'Ritorno 3v: la copia delle funzioni non è completa (backup.funzioni_20261218_3v). Niente modificato.'; end if;
end $chk$;

-- funzioni com'erano (i permessi restano quelli già assegnati)
do $r$ declare r record; begin
  for r in select definizione from backup.funzioni_20261218_3v loop execute r.definizione; end loop;
end $r$;

drop function if exists public.pagamento_registra_spa(text, date, bigint, text, text, text, bigint);
drop function if exists public.pagamento_spa_riapri(text);

-- colonne: via solo se vuote
do $col$ begin
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'incassi' and column_name = 'spa') then
    if exists (select 1 from public.incassi where spa is not null) then
      raise notice 'Ritorno 3v: incassi.spa contiene pagamenti dei servizi, la colonna resta.';
    else
      alter table public.incassi drop constraint if exists incassi_spa_ck;
      alter table public.incassi drop column spa;
    end if;
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'fatture' and column_name = 'parte') then
    if exists (select 1 from public.fatture where parte <> 'ordine') then
      raise notice 'Ritorno 3v: ci sono fatture dei servizi, la colonna fatture.parte resta.';
    else
      alter table public.fatture drop constraint if exists fatture_parte_ck;
      alter table public.fatture drop column parte;
    end if;
  end if;
end $col$;

commit;

-- verifica: tutte le colonne devono essere true
select
  (select (public.lp_db_versione() ->> 'patch')) = '3u'                                                         as versione_3u,
  pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) like '%(3r)%'
    and pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) not like '%(3v)%'             as portale_come_3r,
  to_regprocedure('public.pagamento_registra_spa(text, date, bigint, text, text, text, bigint)') is null        as registra_servizi_tolta;
