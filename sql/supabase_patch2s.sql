-- =====================================================================
-- Copia Commissioni · patch 2s · Pagamenti fuori da Stripe, limiti, MFA (v4.11)
-- richiede la 2r · idempotente (si può rieseguire) · nessun dato esistente modificato
--
-- 1) incassi.estremi      : storico dei pagamenti registrati a mano, con gli estremi
--                           [{at, data, importo_c, metodo, riferimento, note, da}], più recente in testa.
-- 2) pagamento_registra() : registra un pagamento ricevuto fuori da Stripe (bonifico con CRO/TRN,
--                           Ri.Ba., SDD bancario, assegno, contanti, escrow, POS, altro).
--                           Se il documento ha un link Stripe non ancora pagato, il link si chiude
--                           (pagamenti.stato = 'annullato') e il documento passa agli incassi manuali.
--                           Chi può: chi vede il documento (stessa regola di doc_select); per i
--                           documenti con link Stripe solo il team. Ogni registrazione è un evento.
-- 3) rate_limits + rate_ok(): limite di frequenza per le Edge Functions pubbliche (solo service_role).
--                           _share_check eseguibile da service_role per lp-allegati (link firmati al cliente).
-- 4) mfa_ok() + policy restrittive "mfa_aal2": chi ha attivato la verifica in due passaggi deve
--                           averla completata (aal2) per leggere o scrivere i dati. Chi non l'ha
--                           attivata non cambia nulla: l'obbligo per il team lo impone l'app v4.11.
-- =====================================================================

do $guard$
begin
  if to_regclass('public.audit_log') is null then raise exception 'Patch 2s: applicare prima la patch 2r.'; end if;
  if to_regclass('public.incassi') is null or to_regclass('public.pagamenti') is null then
    raise exception 'Patch 2s: mancano incassi/pagamenti (patch 2m-2n).'; end if;
  if to_regprocedure('public.is_member(text)') is null or to_regprocedure('public._doc_event(text,text,text,text,text,jsonb)') is null then
    raise exception 'Patch 2s: mancano is_member / _doc_event (patch 2j-2k).'; end if;
end
$guard$;

-- 1) ESTREMI DEI PAGAMENTI REGISTRATI A MANO ------------------------------------
alter table public.incassi add column if not exists estremi jsonb not null default '[]'::jsonb;

-- 2) PAGAMENTO RICEVUTO FUORI DA STRIPE -----------------------------------------
create or replace function public.pagamento_registra(p_doc text, p_data date, p_importo_c bigint, p_metodo text,
                                                     p_riferimento text, p_note text, p_totale_c bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d public.documenti; x public.pagamenti; y public.incassi; voce jsonb; nuovo bigint; st text;
        chiusa text := null; chi text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = auth.uid() or public.is_team() or public.is_member(d.id)) then
    raise exception 'documento non accessibile'; end if;
  if d.status <> 'firmato' then raise exception 'documento non firmato'; end if;
  if p_metodo not in ('bonifico', 'riba', 'sdd', 'assegno', 'contanti', 'escrow', 'pos', 'altro') then
    raise exception 'metodo non valido'; end if;
  if p_importo_c is null or p_importo_c <= 0 then raise exception 'importo non valido'; end if;
  if p_totale_c is null or p_totale_c <= 0 then raise exception 'totale non valido'; end if;
  if p_data is null or p_data > current_date + 1 or p_data < current_date - 3650 then raise exception 'data non valida'; end if;
  if length(coalesce(p_riferimento, '')) > 80 then raise exception 'riferimento troppo lungo (max 80)'; end if;
  if length(coalesce(p_note, '')) > 300 then raise exception 'nota troppo lunga (max 300)'; end if;

  select * into y from public.incassi where doc_id = p_doc;
  if coalesce(y.incassato_c, 0) >= p_totale_c then raise exception 'documento già saldato'; end if;

  -- link Stripe ancora aperto: si chiude, il documento passa agli incassi manuali
  select * into x from public.pagamenti where doc_id = p_doc;
  if found and x.stato <> 'annullato' then
    if not public.is_team() then raise exception 'pagamento digitale: solo il team'; end if;
    if x.stato not in ('da_pagare', 'link_aperto', 'fallito') or x.stripe_sub is not null then
      raise exception 'pagamento già avviato su Stripe: si registra dalla sezione Stripe'; end if;
    chiusa := x.sessione;
    update public.pagamenti
       set stato = 'annullato', sessione_url = null, sessione_scade = null, updated_at = now(),
           eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'pagato_fuori_stripe',
                      'metodo', p_metodo, 'riferimento', nullif(trim(coalesce(p_riferimento, '')), ''), 'da', chi))
                    || coalesce(eventi, '[]'::jsonb), '$[0 to 99]')
     where doc_id = p_doc;
  end if;

  voce := jsonb_build_object('at', now(), 'data', p_data, 'importo_c', p_importo_c, 'metodo', p_metodo,
            'riferimento', nullif(trim(coalesce(p_riferimento, '')), ''), 'note', nullif(trim(coalesce(p_note, '')), ''), 'da', chi);
  nuovo := least(coalesce(y.incassato_c, 0) + p_importo_c, p_totale_c);
  st := case when nuovo >= p_totale_c then 'incassato' else 'parziale' end;
  insert into public.incassi (doc_id, stato, incassato_c, incassato_il, estremi)
  values (p_doc, st, nuovo, p_data, jsonb_build_array(voce))
  on conflict (doc_id) do update
    set stato = st, incassato_c = nuovo,
        incassato_il = greatest(coalesce(incassi.incassato_il, p_data), p_data),
        estremi = jsonb_path_query_array(jsonb_build_array(voce) || incassi.estremi, '$[0 to 49]')
  returning * into y;
  perform public._doc_event(p_doc, 'pagamento_registrato', p_metodo, '', chi, voce - 'at' - 'da');
  return jsonb_build_object('incasso', to_jsonb(y), 'sessione_da_chiudere', chiusa);
end $$;
revoke all on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) from public, anon;
grant execute on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) to authenticated;

-- 3) LIMITE DI FREQUENZA (Edge Functions) ---------------------------------------
create table if not exists public.rate_limits (
  chiave   text primary key,
  finestra timestamptz not null,
  n        int not null
);
alter table public.rate_limits enable row level security;   -- nessuna policy: solo service_role
revoke all on public.rate_limits from anon, authenticated;

create or replace function public.rate_ok(p_chiave text, p_max int, p_sec int) returns boolean
language plpgsql security definer set search_path = public as $$
declare r public.rate_limits;
begin
  insert into public.rate_limits values (left(p_chiave, 200), now(), 1)
  on conflict (chiave) do update set
    n        = case when rate_limits.finestra < now() - make_interval(secs => p_sec) then 1 else rate_limits.n + 1 end,
    finestra = case when rate_limits.finestra < now() - make_interval(secs => p_sec) then now() else rate_limits.finestra end
  returning * into r;
  -- pulizia leggera: le chiavi ferme da un giorno spariscono
  if random() < 0.01 then delete from public.rate_limits where finestra < now() - interval '1 day'; end if;
  return r.n <= p_max;
end $$;
revoke all on function public.rate_ok(text, int, int) from public, anon, authenticated;
grant execute on function public.rate_ok(text, int, int) to service_role;

-- link firmati degli allegati per il cliente (Edge Function lp-allegati, con la service key):
-- stesso controllo token + PIN della pagina di firma, stessi tentativi e blocco
grant execute on function public._share_check(text, text) to service_role;

-- 4) MFA: chi l'ha attivata deve averla completata --------------------------------
create or replace function public.mfa_ok() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(auth.jwt() ->> 'aal', 'aal1') = 'aal2'
      or not exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified')
$$;
revoke all on function public.mfa_ok() from public, anon;
grant execute on function public.mfa_ok() to authenticated;

do $mfa$
declare t text;
begin
  for t in select c.relname from pg_class c
            where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p') and c.relrowsecurity loop
    execute format('drop policy if exists mfa_aal2 on public.%I', t);
    execute format('create policy mfa_aal2 on public.%I as restrictive for all to authenticated using ((select public.mfa_ok()))', t);
  end loop;
end
$mfa$;
drop policy if exists mfa_aal2 on storage.objects;
create policy mfa_aal2 on storage.objects as restrictive for all to authenticated using ((select public.mfa_ok()));

-- VERIFICA (sola lettura): una riga, tutti i controlli a true
select
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'incassi' and column_name = 'estremi') as estremi,
  has_function_privilege('authenticated', 'public.pagamento_registra(text,date,bigint,text,text,text,bigint)', 'execute')   as registra_app,
  not has_function_privilege('anon', 'public.pagamento_registra(text,date,bigint,text,text,text,bigint)', 'execute')        as registra_no_anon,
  not has_function_privilege('authenticated', 'public.rate_ok(text,int,int)', 'execute')                                   as rate_solo_server,
  (select count(*) from pg_policies where policyname = 'mfa_aal2' and schemaname = 'public')
    = (select count(*) from pg_class where relnamespace = 'public'::regnamespace and relkind in ('r', 'p') and relrowsecurity) as mfa_tutte,
  exists (select 1 from pg_policies where schemaname = 'storage' and policyname = 'mfa_aal2')                               as mfa_storage,
  has_function_privilege('service_role', 'public._share_check(text,text)', 'execute')
    and not has_function_privilege('anon', 'public._share_check(text,text)', 'execute')                                      as share_check_server,
  (select count(*) from auth.mfa_factors where status = 'verified')                                                         as fattori_attivi;
