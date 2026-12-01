-- =====================================================================
-- Copia Commissioni · patch 2j · per l'app v4.0.0
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Idempotente: si può rieseguire. Non modifica né cancella dati esistenti.
-- Eseguire tutto insieme in SQL Editor, poi l'app v4.0.0.
--
-- 1) Allegati: anche immagini, Word, Excel, email, ZIP · fino a 10 MB
-- 2) Clienti: email e telefoni multipli
-- 3) Listino: sottogruppi (campo "gruppo")
-- 4) Storico invii e accessi per documento (non modificabile dagli operatori)
-- 5) Link al cliente anche per bozze (anteprima) e firmati (consultazione)
-- 6) Firma del mandato SEPA / autorizzazione Ri.Ba. via link (slot "mand")
-- =====================================================================

-- 1) ALLEGATI ----------------------------------------------------------
update storage.buckets
set file_size_limit = 10485760,
    allowed_mime_types = array[
      'application/pdf','image/jpeg','image/png','image/webp','image/heic',
      'application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation',
      'application/vnd.oasis.opendocument.text','application/vnd.oasis.opendocument.spreadsheet',
      'text/plain','text/csv','message/rfc822','application/vnd.ms-outlook','application/zip','application/pkcs7-mime']
where id = 'allegati';
-- il bucket "firmati" (copie firmate) resta solo PDF, 5 MB

-- 2) CLIENTI -----------------------------------------------------------
alter table public.clienti add column if not exists emails   jsonb not null default '[]'::jsonb;
alter table public.clienti add column if not exists telefoni jsonb not null default '[]'::jsonb;

-- 3) LISTINO -----------------------------------------------------------
alter table public.listino_items add column if not exists gruppo text not null default '';

-- 4) STORICO EVENTI ----------------------------------------------------
-- Nessun vincolo verso documenti: lo storico resta anche se il documento viene eliminato.
create table if not exists public.doc_events(
  id        bigint generated always as identity primary key,
  doc_id    text not null,
  at        timestamptz not null default now(),
  action    text not null,
  channel   text not null default '',
  recipient text not null default '',
  actor     text not null default '',
  actor_id  uuid,
  ip        text not null default '',
  detail    jsonb not null default '{}'::jsonb
);
create index if not exists doc_events_doc_idx on public.doc_events(doc_id, at desc);
alter table public.doc_events enable row level security;
-- nessun accesso diretto: si scrive e si legge solo con le funzioni qui sotto
revoke all on public.doc_events from anon, authenticated;
grant select, insert, update, delete on public.doc_events to service_role;

create or replace function public._doc_ip()
returns text language plpgsql stable as $$
begin
  return split_part(coalesce(current_setting('request.headers', true)::json ->> 'x-forwarded-for',''), ',', 1);
exception when others then return '';
end $$;

create or replace function public._doc_event(p_id text, p_action text, p_channel text, p_to text, p_actor text, p_detail jsonb)
returns void language sql security definer set search_path = public as $$
  insert into public.doc_events(doc_id, action, channel, recipient, actor, actor_id, ip, detail)
  values (p_id, p_action, coalesce(p_channel,''), left(coalesce(p_to,''),500), coalesce(p_actor,''),
          auth.uid(), public._doc_ip(), coalesce(p_detail,'{}'::jsonb));
$$;
revoke execute on function public._doc_ip() from public, anon, authenticated;
revoke execute on function public._doc_event(text,text,text,text,text,jsonb) from public, anon, authenticated;

-- eventi che l'app può registrare: solo azioni dell'operatore.
-- Aperture, PIN errati, firme e link li scrive il server: non si possono falsificare.
create or replace function public.log_doc_event(p_id text, p_action text, p_channel text default '', p_to text default '', p_detail jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not exists (select 1 from public.documenti d where d.id = p_id
                 and (d.owner = auth.uid() or public.is_team() or public.is_member(d.id))) then
    raise exception 'non autorizzato';
  end if;
  if p_action not in ('email','email_eml','condivisione','pdf','link_copiato','pin_copiato','documento','firma_cartacea','emesso') then
    raise exception 'azione non ammessa';
  end if;
  perform public._doc_event(p_id, p_action, p_channel, p_to, coalesce(auth.jwt() ->> 'email',''), p_detail);
end $$;
revoke execute on function public.log_doc_event(text,text,text,text,jsonb) from public, anon;
grant execute on function public.log_doc_event(text,text,text,text,jsonb) to authenticated;

create or replace function public.list_doc_events(p_id text)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from public.documenti d where d.id = p_id
                           and (d.owner = auth.uid() or public.is_team() or public.is_member(d.id)))
  then coalesce((select jsonb_agg(jsonb_build_object('at',e.at,'action',e.action,'channel',e.channel,'recipient',e.recipient,
                  'actor',e.actor,'ip',e.ip,'detail',e.detail) order by e.at desc)
                 from public.doc_events e where e.doc_id = p_id), '[]'::jsonb)
  else '[]'::jsonb end
$$;
revoke execute on function public.list_doc_events(text) from public, anon;
grant execute on function public.list_doc_events(text) to authenticated;

-- 5) LINK AL CLIENTE ---------------------------------------------------
-- controllo token + PIN, senza registrare l'apertura (usato da firma e annullamento)
create or replace function public._share_check(p_token text, p_pin text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
declare x public.doc_shares; d public.documenti; left_ int;
begin
  select * into x from public.doc_shares where token = p_token;
  if not found then return jsonb_build_object('error','LINK_NON_VALIDO'); end if;
  if x.expires < now() then return jsonb_build_object('error','LINK_SCADUTO'); end if;
  if x.attempts >= 5 then return jsonb_build_object('error','LINK_BLOCCATO'); end if;
  if extensions.crypt(coalesce(p_pin,''), x.pin_hash) <> x.pin_hash then
    update public.doc_shares set attempts = attempts + 1 where doc_id = x.doc_id;
    left_ := 4 - x.attempts;
    perform public._doc_event(x.doc_id,'pin_errato','link','','cliente (link)',jsonb_build_object('tentativi_rimasti',greatest(left_,0)));
    return jsonb_build_object('error', case when left_ <= 0 then 'LINK_BLOCCATO' else 'PIN_ERRATO' end, 'left', greatest(left_,0));
  end if;
  update public.doc_shares set attempts = 0 where doc_id = x.doc_id;
  select * into d from public.documenti where id = x.doc_id;
  return jsonb_build_object('id', d.id, 'numero', d.numero, 'status', d.status, 'hash', d.hash,
    'hash_ver', d.hash_ver, 'payload', d.payload, 'expires', x.expires);
end $function$;
revoke execute on function public._share_check(text,text) from public, anon, authenticated;

create or replace function public.open_shared_doc(p_token text, p_pin text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
declare r jsonb;
begin
  r := public._share_check(p_token, p_pin);
  if not (r ? 'error') then
    perform public._doc_event(r->>'id','link_aperto','link+pin','','cliente (link+PIN)',jsonb_build_object('stato',r->>'status'));
  end if;
  return r;
end $function$;

-- il link si crea per bozze (anteprima), emessi (firma) e firmati (consultazione)
create or replace function public.create_share(p_id text, p_token text, p_pin text, p_days integer)
returns timestamp with time zone language plpgsql security definer set search_path to 'public','extensions' as $function$
declare d public.documenti; exp timestamptz;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id;
  if not found then raise exception 'documento non trovato'; end if;
  if not (d.owner = auth.uid() or public.is_team()) then raise exception 'non autorizzato'; end if;
  if d.status not in ('bozza','emesso','firmato') then raise exception 'stato non condivisibile'; end if;
  if length(p_token) < 40 then raise exception 'token non valido'; end if;
  if p_pin !~ '^\d{6}$' then raise exception 'PIN non valido'; end if;
  exp := now() + make_interval(days => greatest(1, least(coalesce(p_days, 30), 365)));
  insert into public.doc_shares(doc_id, token, pin_hash, expires, attempts, created_by)
  values (p_id, p_token, extensions.crypt(p_pin, extensions.gen_salt('bf')), exp, 0, auth.uid())
  on conflict (doc_id) do update set token = excluded.token, pin_hash = excluded.pin_hash,
    expires = excluded.expires, attempts = 0, created_by = excluded.created_by, created_at = now();
  perform public._doc_event(p_id,'link_creato','link+pin','',coalesce(auth.jwt() ->> 'email',''),
    jsonb_build_object('scade',exp,'stato',d.status));
  return exp;
end $function$;

create or replace function public.revoke_share(p_id text)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  delete from public.doc_shares s using public.documenti d
  where s.doc_id = p_id and d.id = p_id and (d.owner = auth.uid() or public.is_team());
  if found then
    perform public._doc_event(p_id,'link_revocato','link+pin','',coalesce(auth.jwt() ->> 'email',''),'{}'::jsonb);
  end if;
end $function$;

-- 6) FIRMA VIA LINK, CON MANDATO / AUTORIZZAZIONE ----------------------
create or replace function public.sign_shared_doc(p_token text, p_pin text, p_slot text, p_sign jsonb, p_hash text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
declare r jsonb; d public.documenti; s jsonb; newp jsonb; st text; ip text; serve_mand boolean;
begin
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
  if st = 'firmato' then delete from public.doc_shares where doc_id = d.id; end if;
  return jsonb_build_object('ok', true, 'status', st);
end $function$;

create or replace function public.redo_shared_sign(p_token text, p_pin text, p_slot text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
declare r jsonb; d public.documenti; newp jsonb; ip text; entry jsonb;
begin
  r := public._share_check(p_token, p_pin);
  if r ? 'error' then return r; end if;
  if p_slot not in ('acc','vess','mand') then return jsonb_build_object('error','SLOT_NON_VALIDO'); end if;
  select * into d from public.documenti where id = r->>'id';
  if d.status <> 'emesso' then return jsonb_build_object('error','STATO_NON_MODIFICABILE'); end if;
  if jsonb_typeof(d.payload->'sign'->p_slot) is distinct from 'object' then return jsonb_build_object('error','FIRMA_ASSENTE'); end if;
  begin ip := split_part(coalesce(current_setting('request.headers', true)::json ->> 'x-forwarded-for',''), ',', 1); exception when others then ip := ''; end;
  entry := jsonb_build_object('at', now(), 'slot', p_slot, 'action', 'annullata',
    'by', 'cliente (link+PIN)', 'ip', ip, 'firmatario', coalesce(d.payload->'sign'->p_slot->>'nome',''));
  newp := jsonb_set(coalesce(d.payload,'{}'::jsonb), array['sign', p_slot], 'null'::jsonb, true);
  newp := jsonb_set(newp, '{meta}', coalesce(newp->'meta','{}'::jsonb), true);
  newp := jsonb_set(newp, '{meta,signLog}', coalesce(newp->'meta'->'signLog','[]'::jsonb) || jsonb_build_array(entry), true);
  update public.documenti set payload = newp, updated_at = now(),
    signed = jsonb_build_object('lp', jsonb_typeof(newp->'sign'->'lp')='object', 'acc', jsonb_typeof(newp->'sign'->'acc')='object',
                                'vess', jsonb_typeof(newp->'sign'->'vess')='object', 'mand', jsonb_typeof(newp->'sign'->'mand')='object')
  where id = d.id;
  perform public._doc_event(d.id,'firma_annullata','link+pin','','cliente (link+PIN)',jsonb_build_object('slot',p_slot));
  return jsonb_build_object('ok', true, 'payload', newp);
end $function$;

-- condivisione con operatori: ora resta traccia nello storico
create or replace function public.add_member(p_id text, p_email text)
returns text language plpgsql security definer set search_path to 'public','auth' as $function$
declare u auth.users; d public.documenti;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id;
  if not found then raise exception 'Documento non trovato (salvalo prima di condividerlo)'; end if;
  if not (d.owner = auth.uid() or public.is_team()) then raise exception 'Solo il mittente o il team possono condividere'; end if;
  select * into u from auth.users where lower(email) = lower(trim(p_email)) and email_confirmed_at is not null;
  if not found then raise exception 'Nessun operatore registrato con questa email'; end if;
  if u.id = d.owner then raise exception 'È già il mittente del documento'; end if;
  insert into public.doc_members(doc_id, user_id, email, added_by) values (p_id, u.id, u.email, auth.uid())
  on conflict (doc_id, user_id) do nothing;
  perform public._doc_event(p_id,'operatore_aggiunto','app',u.email,coalesce(auth.jwt() ->> 'email',''),'{}'::jsonb);
  return u.email;
end $function$;

create or replace function public.remove_member(p_id text, p_email text)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  delete from public.doc_members m using public.documenti d
  where m.doc_id = p_id and d.id = p_id and lower(m.email) = lower(trim(p_email))
    and (d.owner = auth.uid() or public.is_team());
  if found then
    perform public._doc_event(p_id,'operatore_rimosso','app',lower(trim(p_email)),coalesce(auth.jwt() ->> 'email',''),'{}'::jsonb);
  end if;
end $function$;

-- listino condiviso a token: anche il sottogruppo
create or replace function public.open_listino(p_token text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare s public.listino_shares; liv text;
begin
  select * into s from public.listino_shares where token = p_token;
  if not found then return jsonb_build_object('error','LINK_NON_VALIDO'); end if;
  if s.expires < now() then return jsonb_build_object('error','LINK_SCADUTO'); end if;
  update public.listino_shares set opens = opens + 1 where token = p_token;
  liv := s.livello;
  return jsonb_build_object('livello', liv, 'etichetta', s.etichetta, 'expires', s.expires,
    'stamp', public.listino_stamp(),
    'items', coalesce((select jsonb_agg(jsonb_build_object(
      'id', i.id, 'cat', i.cat, 'gruppo', i.gruppo, 'nome', i.nome, 'contenuto', i.contenuto, 'specs', i.specs,
      'unita', i.unita, 'model', i.model, 'note', i.note, 'ord', i.ord,
      'prezzo', i.prezzo,
      'partner', case liv when 'standard' then i.std when 'pro' then i.pro when 'premium' then i.prem else null end,
      'fee_pct', case when liv = 'cliente' then null else i.fee_pct end)
      order by i.cat, i.gruppo, i.ord, i.nome) from public.listino_items i where i.active), '[]'::jsonb));
end $function$;

-- VERIFICA FINALE (sola lettura) ----------------------------------------
select 'bucket allegati' as controllo, (select array_length(allowed_mime_types,1)::text||' formati, '||(file_size_limit/1048576)::text||' MB' from storage.buckets where id='allegati') as esito
union all select 'clienti.emails/telefoni', (select count(*)::text from information_schema.columns where table_schema='public' and table_name='clienti' and column_name in ('emails','telefoni'))||' di 2'
union all select 'listino_items.gruppo', (select count(*)::text from information_schema.columns where table_schema='public' and table_name='listino_items' and column_name='gruppo')||' di 1'
union all select 'doc_events (RLS attiva)', (select relrowsecurity::text from pg_class where oid='public.doc_events'::regclass)
union all select 'funzioni storico', (select count(*)::text from pg_proc where proname in ('log_doc_event','list_doc_events','_doc_event','_share_check'))||' di 4'
union all select 'grant authenticated su doc_events (atteso 0)', (select count(*)::text from information_schema.role_table_grants where table_name='doc_events' and grantee in ('anon','authenticated'));
