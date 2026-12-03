-- =====================================================================
-- Copia Commissioni · patch 2p · Comunicazioni sui pagamenti per tipo (v4.9)
-- richiede la 2n · idempotente (si può rieseguire) · nessun dato esistente cancellato
--
-- incasso_sollecito(p_doc, p_canale, p_a, p_tipo) registra ogni messaggio inviato al cliente
-- con il suo scopo:
--   p_tipo   link       = primo invio del link di pagamento
--            promemoria = promemoria del link già inviato
--            sollecito  = sollecito di pagamento (fattura/ordine da saldare)   ← predefinito
--   p_canale whatsapp | email | altro (copiato e inviato da un altro canale)
-- La versione a 3 argomenti viene sostituita: le chiamate esistenti (senza p_tipo) continuano
-- a funzionare e risultano "sollecito".
-- Backup della funzione sostituita: backup.funzioni_20261203_2p
-- =====================================================================

do $guard$
begin
  if to_regclass('public.incassi') is null then raise exception 'Patch 2p: applicare prima la patch 2n.'; end if;
end
$guard$;

create schema if not exists backup;
do $bk$
begin
  if to_regclass('backup.funzioni_20261203_2p') is null then
    create table backup.funzioni_20261203_2p as
      select p.proname::text as nome, pg_get_function_identity_arguments(p.oid) as argomenti,
             pg_get_functiondef(p.oid) as definizione, now() as salvata_il
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'public' and p.proname = 'incasso_sollecito';
  end if;
end
$bk$;
revoke all on all tables in schema backup from anon, authenticated;

drop function if exists public.incasso_sollecito(text, text, text);
create or replace function public.incasso_sollecito(p_doc text, p_canale text, p_a text, p_tipo text default 'sollecito')
returns jsonb language plpgsql security invoker set search_path to 'public' as $function$
declare s jsonb; r public.incassi; t text := coalesce(nullif(p_tipo, ''), 'sollecito');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if p_canale not in ('whatsapp','email','altro') then raise exception 'canale non valido'; end if;
  if t not in ('sollecito','link','promemoria') then raise exception 'tipo di messaggio non valido'; end if;
  s := jsonb_build_object('at', now(), 'canale', p_canale, 'tipo', t, 'a', left(coalesce(p_a,''), 120),
                          'da', coalesce(auth.jwt() ->> 'email',''));
  insert into public.incassi(doc_id, solleciti) values (p_doc, jsonb_build_array(s))
  on conflict (doc_id) do update set solleciti = jsonb_path_query_array(jsonb_build_array(s) || incassi.solleciti, '$[0 to 49]')
  returning * into r;
  if r.doc_id is null then raise exception 'documento non accessibile'; end if;
  return to_jsonb(r);
end $function$;
revoke execute on function public.incasso_sollecito(text, text, text, text) from public, anon;
grant execute on function public.incasso_sollecito(text, text, text, text) to authenticated;

do $chk$
begin
  if to_regprocedure('public.incasso_sollecito(text,text,text,text)') is null then raise exception 'Patch 2p: funzione mancante'; end if;
  if to_regprocedure('public.incasso_sollecito(text,text,text)') is not null then raise exception 'Patch 2p: resta la versione a 3 argomenti'; end if;
  raise notice 'Patch 2p applicata: incasso_sollecito con tipo (link, promemoria, sollecito) e canale altro.';
end
$chk$;
