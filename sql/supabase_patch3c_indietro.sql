-- Copia Commissioni · ritorno dalla patch 3c: chi ha scelto il tedesco torna all'italiano
begin;
update public.utenti_profilo set lingua = 'it' where lingua = 'de';
alter table public.utenti_profilo drop constraint if exists utenti_profilo_lingua_check;
alter table public.utenti_profilo add constraint utenti_profilo_lingua_check check (lingua in ('it','en','tr'));
do $$ declare d text; begin
  select def into d from backup.funzioni_20261211_3c where proname = 'profilo_salva';
  if d is not null then execute d; end if;
end $$;
commit;
