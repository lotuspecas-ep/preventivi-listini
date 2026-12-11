-- Copia Commissioni · patch 3c (v4.24) · tedesco tra le lingue dell'interfaccia
-- utenti_profilo.lingua accetta 'de'; profilo_salva lo salva. Nient'altro cambia.
-- Prima: backup della definizione in uso (backup.funzioni_20261211_3c).
begin;
create schema if not exists backup;
create table if not exists backup.funzioni_20261211_3c as
  select p.proname, pg_get_functiondef(p.oid) as def, now() as at
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname = 'profilo_salva';

alter table public.utenti_profilo drop constraint if exists utenti_profilo_lingua_check;
alter table public.utenti_profilo add constraint utenti_profilo_lingua_check check (lingua in ('it','en','tr','de'));

create or replace function public.profilo_salva(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare old public.utenti_profilo; cambi jsonb := '{}'::jsonb; k text;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  perform public.mio_profilo();
  select * into old from public.utenti_profilo where user_id = auth.uid();
  update public.utenti_profilo set
    nome = coalesce(left(btrim(p ->> 'nome'),80), nome),
    cognome = coalesce(left(btrim(p ->> 'cognome'),80), cognome),
    telefono = coalesce(left(btrim(p ->> 'telefono'),40), telefono),
    lingua = case when p ->> 'lingua' in ('it','en','tr','de') then p ->> 'lingua' else lingua end,
    guida_vista = coalesce((p ->> 'guida_vista')::boolean, guida_vista),
    updated_at = now(), updated_email = auth.jwt() ->> 'email'
  where user_id = auth.uid();
  foreach k in array array['nome','cognome','telefono'] loop
    if p ? k and coalesce(btrim(p ->> k),'') is distinct from (to_jsonb(old) ->> k) then cambi := cambi || jsonb_build_object(k, true); end if;
  end loop;
  if cambi <> '{}'::jsonb then perform public._utente_evento(auth.uid(), 'profilo_aggiornato', null, cambi); end if;
end $$;
revoke execute on function public.profilo_salva(jsonb) from public, anon;
grant execute on function public.profilo_salva(jsonb) to authenticated;
commit;

-- verifica (tutte true)
select 'vincolo con de' as controllo, pg_get_constraintdef(c.oid) like '%''de''%' as ok
  from pg_constraint c where c.conname = 'utenti_profilo_lingua_check'
union all select 'profilo_salva con de', pg_get_functiondef('public.profilo_salva(jsonb)'::regprocedure) like '%''tr'',''de''%'
union all select 'backup presente', exists (select 1 from backup.funzioni_20261211_3c);
