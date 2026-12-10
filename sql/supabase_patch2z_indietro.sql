-- Copia Commissioni · ritorno indietro della patch 2z (v4.17.0) · 10/12/2026
-- Rimette le funzioni salvate in backup.funzioni_20261210_2z e i vincoli della 2x.
-- Si ferma se esistono già richieste di pagamento (tipo 'pagamento'): in quel caso vanno prima
-- annullate o eliminate a mano, decidendo con Edoardo.
begin;
do $ind$
declare r record;
begin
  if to_regclass('backup.funzioni_20261210_2z') is null then raise exception '2z indietro: backup assente, niente da ripristinare'; end if;
  if exists (select 1 from public.documenti where tipo = 'pagamento') then
    raise exception '2z indietro: esistono richieste di pagamento (PG-). Niente modificato.';
  end if;
  for r in select definizione from backup.funzioni_20261210_2z loop execute r.definizione; end loop;
end
$ind$;
drop function if exists public.next_numero_pg();
drop function if exists public.pg_annulla(text, text);
alter table public.documenti drop constraint if exists documenti_tipo_ck;
alter table public.documenti add constraint documenti_tipo_ck check (tipo in ('preventivo', 'ordine'));
alter table public.documenti drop constraint if exists documenti_stato_ck;
alter table public.documenti add constraint documenti_stato_ck check (
     (tipo = 'ordine' and status in ('bozza', 'emesso', 'firmato', 'annullato'))
  or (tipo = 'preventivo' and status in ('bozza', 'inviato', 'accettato', 'rifiutato', 'scaduto')));
delete from public.numeratori where serie = 'PG';
revoke all on function public._prossimo(text), public.guard_locked(), public.documenti_ins_guard(), public._conservazione()
  from public, anon, authenticated;
commit;

-- Verifica (attese: tutte true)
select
  pg_get_constraintdef((select oid from pg_constraint where conname = 'documenti_tipo_ck')) not like '%pagamento%' as tipo_come_2x,
  to_regprocedure('public.next_numero_pg()') is null                                                         as senza_numero_pg,
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
     and position('v4.17 (2z)' in p.prosrc) > 0) = 0                                                          as funzioni_come_prima;
