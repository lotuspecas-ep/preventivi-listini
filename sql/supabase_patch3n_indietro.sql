-- Copia Commissioni · ritorno dalla patch 3n (abbonamento senza scadenza, app v4.36)
-- Rimette portale_apri e clienti_tecnico come erano (copia in backup.funzioni_20261216_3n), toglie le funzioni delle disdette e sposta la
-- tabella public.rinnovi in backup.rinnovi_20261216 (le disdette registrate non si perdono: si possono rileggere da lì).
-- Dopo il ritorno l'app v4.36 continua a funzionare: non mostra né registra disdette («serve la patch 3n»).
-- Le chiusure già impostate su Stripe restano come sono.
begin;
do $$ declare r record; n int := 0; begin
  if to_regclass('backup.funzioni_20261216_3n') is null then raise exception 'Copia della patch 3n assente: niente da rimettere.'; end if;
  for r in select proname, def from backup.funzioni_20261216_3n loop execute r.def; n := n + 1; end loop;
  if n <> 2 then raise exception 'Copia della patch 3n incompleta (% funzioni su 2).', n; end if;
end $$;
drop function if exists public.rinnovo_disdetta(text, date, date, text);
drop function if exists public.rinnovo_disdetta_annulla(text, text);
drop function if exists public._coperture_doc(text, text);
do $$ begin
  if to_regclass('public.rinnovi') is not null then
    if to_regclass('backup.rinnovi_20261216') is not null then
      insert into backup.rinnovi_20261216 select * from public.rinnovi on conflict do nothing;
      drop table public.rinnovi;
    else
      alter table public.rinnovi set schema backup;
      alter table backup.rinnovi rename to rinnovi_20261216;
    end if;
  end if;
end $$;
commit;
select to_regclass('public.rinnovi') is null as tabella_tolta,
       to_regprocedure('public.rinnovo_disdetta(text, date, date, text)') is null as funzioni_tolte,
       pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) not like '%v4.36 (3n)%' as portale_come_prima,
       pg_get_functiondef('public.clienti_tecnico()'::regprocedure) not like '%v4.36 (3n)%' as tecnico_come_prima;
