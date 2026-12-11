-- Copia Commissioni · patch 3d (v4.24.2) · lingua di ogni utente decisa anche dagli amministratori
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf). Idempotente. Richiede la 3c (lingua 'de').
--
-- 1) utenti_lingue(): lingua di ogni utente che chi chiama può vedere in Utenti e accessi
--    (amministratore: tutti; titolare: i colleghi e la rete che gestisce; ognuno: sé stesso).
-- 2) utente_lingua_salva(utente, lingua): solo gli amministratori del team cambiano la lingua di un altro
--    utente. Resta nelle attività dell'utente ("lingua_modificata", prima → dopo).
--    Vale dal prossimo accesso (o ricaricamento) dell'utente: l'app applica la lingua del profilo all'ingresso.
-- Nessuna funzione esistente viene sostituita; nessuna tabella cambia. Indietro: supabase_patch3d_indietro.sql
begin;

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'utenti_profilo_lingua_check'
                 and pg_get_constraintdef(oid) like '%''de''%') then
    raise exception 'Esegui prima supabase_patch3c.sql (la lingua ''de'' non è ancora ammessa).';
  end if;
end $$;

create or replace function public.utenti_lingue() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(p.user_id::text, p.lingua), '{}'::jsonb)
  from public.utenti_profilo p
  where auth.uid() is not null
    and (p.user_id = auth.uid() or public.is_admin() or public.puo_gestire_utente(p.user_id))
$$;

create or replace function public.utente_lingua_salva(p_user uuid, p_lingua text) returns text
language plpgsql security definer set search_path = public as $$
declare prima text;
begin
  if auth.uid() is null then raise exception 'NON_AUTENTICATO'; end if;
  if not public.is_admin() then raise exception 'NON_AUTORIZZATO'; end if;
  if p_lingua is null or p_lingua not in ('it','en','tr','de') then raise exception 'LINGUA_NON_VALIDA'; end if;
  select lingua into prima from public.utenti_profilo where user_id = p_user for update;
  if not found then raise exception 'PROFILO_ASSENTE'; end if;
  if prima is distinct from p_lingua then
    update public.utenti_profilo set lingua = p_lingua, updated_at = now(), updated_email = auth.jwt() ->> 'email'
     where user_id = p_user;
    perform public._utente_evento(p_user, 'lingua_modificata', null, jsonb_build_object('prima', prima, 'dopo', p_lingua));
  end if;
  return p_lingua;
end $$;

revoke execute on function public.utenti_lingue(), public.utente_lingua_salva(uuid, text) from public, anon;
grant execute on function public.utenti_lingue(), public.utente_lingua_salva(uuid, text) to authenticated;
commit;

-- verifica (tutte true)
select 'utenti_lingue presente' as controllo, to_regprocedure('public.utenti_lingue()') is not null as ok
union all select 'utente_lingua_salva presente', to_regprocedure('public.utente_lingua_salva(uuid,text)') is not null
union all select 'anon senza accesso', not has_function_privilege('anon', 'public.utente_lingua_salva(uuid,text)', 'execute')
union all select 'authenticated con accesso', has_function_privilege('authenticated', 'public.utente_lingua_salva(uuid,text)', 'execute');
