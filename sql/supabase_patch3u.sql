-- =====================================================================
-- Copia Commissioni · patch 3u · Area clienti dopo la firma online, correzione (app v4.41) · 18/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3u_indietro.sql
--
-- Perché (prova dal vivo del 18/12/2026, ordine di prova LP-2026-0050):
--   alla firma completa sign_shared_doc cancella il link con PIN; subito dopo l'app chiedeva l'area clienti
--   a portale_link_firma con lo stesso link e riceveva LINK_NON_VALIDO. Il riquadro dell'area clienti non compariva mai.
--
-- Cosa cambia:
--   1) sign_shared_doc: quando la firma rende l'ordine «firmato», prima di cancellare il link con PIN chiama
--      portale_link_firma (stesse regole della 3t) e ne mette il risultato nella chiave «portale» della risposta.
--      Un errore del portale non ferma la firma: la firma resta registrata, il riquadro semplicemente non compare.
--      Il resto della funzione è identico a quello in produzione (2j).
--   2) lp_db_versione: 3u. Copia di sign_shared_doc e lp_db_versione in backup.funzioni_20261218_3u.
-- Niente cambia per documenti, impronte, PIN, firme già registrate e link del portale esistenti.
-- Si ferma se manca la 3t o se sign_shared_doc non è quella della 2j (o già la 3u): niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
declare src text;
begin
  if to_regprocedure('public.lp_db_versione()') is null or coalesce(public.lp_db_versione() ->> 'patch', '') < '3t' then
    raise exception 'Patch 3u: serve la patch 3t. Niente modificato.'; end if;
  if to_regprocedure('public.portale_link_firma(text, text)') is null or to_regprocedure('public.sign_shared_doc(text, text, text, jsonb, text)') is null then
    raise exception 'Patch 3u: mancano portale_link_firma (3t) o sign_shared_doc (2j). Niente modificato.'; end if;
  select replace(p.prosrc, E'\r\n', E'\n') into src from pg_proc p where p.oid = 'public.sign_shared_doc(text, text, text, jsonb, text)'::regprocedure;
  if md5(src) <> '97f9484ecfcd65585e5bf4ce549f2776' and position('(3u)' in src) = 0 then
    raise exception 'Patch 3u: sign_shared_doc non è quella attesa (2j). Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261218_3u (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261218_3u enable row level security;
insert into backup.funzioni_20261218_3u (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid in ('public.lp_db_versione()'::regprocedure, 'public.sign_shared_doc(text, text, text, jsonb, text)'::regprocedure)
   and position('(3u)' in p.prosrc) = 0
on conflict (nome) do nothing;

-- 1) firma dal link: a firma completa anche il link dell'area clienti --------------------------------------
create or replace function public.sign_shared_doc(p_token text, p_pin text, p_slot text, p_sign jsonb, p_hash text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
declare r jsonb; d public.documenti; s jsonb; newp jsonb; st text; ip text; serve_mand boolean; por jsonb;
begin
  -- (3u) a firma completa restituisce anche il link dell'area clienti, prima di chiudere il link con PIN
  r := public._share_check(p_token, p_pin);
  if r ? 'error' then return r; end if;
  select * into d from public.documenti where id = r->>'id';
  serve_mand := coalesce((d.payload->'pay'->'mod'->>'on')::boolean, false)
                and coalesce(d.payload->'pay'->>'method','') in ('sdd','riba');
  if p_slot not in ('acc','vess','mand') or (p_slot = 'mand' and not serve_mand) then
    return jsonb_build_object('error','SLOT_NON_VALIDO'); end if;
  if d.status <> 'emesso' then return jsonb_build_object('error','STATO_NON_FIRMABILE'); end if;
  if p_hash is distinct from d.hash then return jsonb_build_object('error','HASH_DIVERSO'); end if;
  if d.payload -> 'sign' -> p_slot is not null and jsonb_typeof(d.payload -> 'sign' -> p_slot) = 'object' then
    return jsonb_build_object('error','GIA_FIRMATO'); end if;
  begin ip := split_part(coalesce(current_setting('request.headers', true)::json ->> 'x-forwarded-for',''), ',', 1); exception when others then ip := ''; end;
  s := (p_sign - 'server') || jsonb_build_object('docHash', d.hash, 'channel', 'link+pin',
       'server', jsonb_build_object('ts', now(), 'ip', ip));
  newp := jsonb_set(coalesce(d.payload,'{}'::jsonb), array['sign', p_slot], s, true);
  st := case when jsonb_typeof(newp->'sign'->'acc')='object' and jsonb_typeof(newp->'sign'->'vess')='object'
              and (not serve_mand or jsonb_typeof(newp->'sign'->'mand')='object')
         then 'firmato' else 'emesso' end;
  update public.documenti set payload = newp, status = st, updated_at = now(),
    signed = jsonb_build_object('lp', jsonb_typeof(newp->'sign'->'lp')='object', 'acc', jsonb_typeof(newp->'sign'->'acc')='object',
                                'vess', jsonb_typeof(newp->'sign'->'vess')='object', 'mand', jsonb_typeof(newp->'sign'->'mand')='object')
  where id = d.id;
  perform public._doc_event(d.id,'firma','link+pin','','cliente (link+PIN)',
    jsonb_build_object('slot',p_slot,'stato',st,'firmatario',coalesce(p_sign->>'nome','')));
  if st = 'firmato' then
    -- (3u) area clienti con lo stesso link e PIN (regole della 3t), finché il link esiste ancora; un errore non ferma la firma
    begin
      if to_regprocedure('public.portale_link_firma(text, text)') is not null then por := public.portale_link_firma(p_token, p_pin); end if;
    exception when others then por := null;
    end;
    delete from public.doc_shares where doc_id = d.id;
  end if;
  return jsonb_build_object('ok', true, 'status', st) || case when por is null then '{}'::jsonb else jsonb_build_object('portale', por) end;
end $function$;

-- 2) versione ---------------------------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3u) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3u')
$$;
revoke all on function public.lp_db_versione() from public, anon;
grant execute on function public.lp_db_versione() to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  (select (public.lp_db_versione() ->> 'patch')) = '3u'                                                        as versione,
  pg_get_functiondef('public.sign_shared_doc(text, text, text, jsonb, text)'::regprocedure) like '%(3u)%'      as firma_3u,
  has_function_privilege('anon', 'public.sign_shared_doc(text, text, text, jsonb, text)', 'execute')           as firma_cliente,
  (select count(*) from backup.funzioni_20261218_3u) = 2                                                       as copia_2_funzioni;
