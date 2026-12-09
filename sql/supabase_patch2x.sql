-- Copia Commissioni · patch 2x (v4.15 · Preventivi e Ordini) · 09/12/2026
--
-- 1) documenti.tipo ('preventivo' | 'ordine', predefinito 'ordine') e stati per tipo:
--      preventivo: bozza → inviato → accettato | rifiutato | scaduto
--      ordine:     bozza → emesso → firmato, più annullato (bozza nata da un preventivo che non va avanti)
--    Collegamenti preventivo_id (sull'ordine) e ordine_id (sul preventivo); valido_fino; dati di
--    accettazione e rifiuto. Tutto fuori dall'impronta (contentString usa solo il payload senza sign e meta).
-- 2) Numerazione con contatore atomico (public.numeratori) per serie e anno: LP (ordini, assegnato
--    all'emissione dall'app) e PV (preventivi). Il contatore non scende mai sotto il numero più alto già
--    usato, compresi i numeri LP delle bozze convertite (payload.meta.numeroPrecedente): nessun doppione,
--    nessun numero riusato. next_numero() resta con la stessa firma; nuova next_numero_pv().
-- 3) Link del preventivo senza PIN (public.prev_shares, token di 48 caratteri esadecimali, revocabile).
--    Pagina del cliente: Edge Function lp-preventivi (service_role) → prev_apri / prev_cliente_esito.
--    Dall'app: prev_link_crea, prev_link_info, prev_link_revoca, prev_esito (accettazione o rifiuto
--    per conto del cliente: autore del preventivo o amministratore del team), ordine_annulla.
--    L'accettazione crea la bozza di ordine collegata (numero all'emissione).
-- 4) guard_locked: tipo fisso, numero coerente con la serie, preventivo inviato immutabile, accettazione
--    e rifiuto solo dalle funzioni dedicate, ordine annullato definitivo. Controllo anche sugli inserimenti.
-- 5) create_share: il link con PIN resta solo per gli ordini. log_doc_event: azione prev_inviato.
-- 6) _conservazione: preventivi rifiutati o scaduti e ordini annullati dopo 24 mesi (bozze 12 mesi come oggi).
--    Nuovo job giornaliero lp-preventivi-scadenze (inviato → scaduto dopo valido_fino).
-- 7) Migrazione: le 7 bozze confermate da Edoardo il 09/12/2026 diventano preventivi PV-2026-0001…0007
--    (ordine di creazione). Payload invariato salvo head.numero e meta.numeroPrecedente; updated_at
--    aggiornato (una copia locale più vecchia nel browser non riscrive il numero). Elenco delle conversioni
--    in backup.conversioni_2x; evento convertito_in_preventivo.
--
-- Idempotente: si può rieseguire (la conversione riguarda solo i 7 numeri elencati, una volta sola).
-- Prima dell'applicazione: backup.documenti_20261209_2x (tabella intera) e backup.funzioni_20261209_2x.
-- Ritorno indietro: sql/supabase_patch2x_indietro.sql.
-- Richiede: patch 2s (rate_limits, rate_ok), estensioni pgcrypto (schema extensions) e pg_cron.

begin;

-- 0) backup ------------------------------------------------------------------------------------------
create schema if not exists backup;
create table if not exists backup.documenti_20261209_2x as select now() as salvato_il, d.* from public.documenti d;
create table if not exists backup.funzioni_20261209_2x as
  select now() as salvato_il, p.proname as nome, pg_get_function_identity_arguments(p.oid) as argomenti,
         pg_get_functiondef(p.oid) as definizione
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname in ('guard_locked', 'next_numero', 'create_share', '_conservazione', 'log_doc_event');
create table if not exists backup.conversioni_2x (
  doc_id text primary key, numero_lp text not null, numero_pv text not null, at timestamptz not null default now());
revoke all on backup.documenti_20261209_2x, backup.funzioni_20261209_2x, backup.conversioni_2x from public, anon, authenticated;

-- 1) colonne e vincoli -------------------------------------------------------------------------------
alter table public.documenti
  add column if not exists tipo text not null default 'ordine',
  add column if not exists preventivo_id text,
  add column if not exists ordine_id text,
  add column if not exists valido_fino date,
  add column if not exists accettato_at timestamptz,
  add column if not exists accettato_da text,
  add column if not exists accettato_per text,
  add column if not exists accettato_come text,
  add column if not exists accettato_hash text,
  add column if not exists accettato_ip text,
  add column if not exists accettato_ua text,
  add column if not exists accettato_prova jsonb,
  add column if not exists rifiutato_at timestamptz,
  add column if not exists rifiutato_da text,
  add column if not exists rifiutato_come text,
  add column if not exists rifiuto_motivo text;
comment on column public.documenti.tipo is 'v4.15: preventivo | ordine';
comment on column public.documenti.accettato_come is 'v4.15: link_cliente | rivenditore (autore o amministratore per conto del cliente)';

alter table public.documenti drop constraint if exists documenti_tipo_ck;
alter table public.documenti add constraint documenti_tipo_ck check (tipo in ('preventivo', 'ordine'));
alter table public.documenti drop constraint if exists documenti_stato_ck;
alter table public.documenti add constraint documenti_stato_ck check (
     (tipo = 'ordine' and status in ('bozza', 'emesso', 'firmato', 'annullato'))
  or (tipo = 'preventivo' and status in ('bozza', 'inviato', 'accettato', 'rifiutato', 'scaduto')));
alter table public.documenti drop constraint if exists documenti_come_ck;
alter table public.documenti add constraint documenti_come_ck check (accettato_come is null or accettato_come in ('link_cliente', 'rivenditore'));
create index if not exists documenti_preventivo_idx on public.documenti (preventivo_id) where preventivo_id is not null;

-- 2) numerazione -------------------------------------------------------------------------------------
create table if not exists public.numeratori (
  serie text not null, anno int not null, ultimo int not null default 0, primary key (serie, anno));
alter table public.numeratori enable row level security;   -- nessuna policy: solo funzioni e service_role
revoke all on public.numeratori from public, anon, authenticated;
grant all on public.numeratori to service_role;

-- numero più alto già usato per serie e anno (anche revisioni -R1 e /2, e numeri LP delle bozze convertite)
create or replace function public._max_numero(p_serie text, p_anno int) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(max((regexp_match(x.n, '^' || p_serie || '-' || p_anno || '-(\d+)'))[1]::int), 0)
    from (select d.numero as n from public.documenti d
          union all
          select d.payload -> 'meta' ->> 'numeroPrecedente' from public.documenti d) x
   where x.n ~ ('^' || p_serie || '-' || p_anno || '-\d+')
$$;

create or replace function public._prossimo(p_serie text) returns text
language plpgsql security definer set search_path = public as $$
declare y int := extract(year from (now() at time zone 'Europe/Rome'))::int; n int;
begin
  if p_serie not in ('LP', 'PV') then raise exception 'serie non valida'; end if;
  insert into public.numeratori as k (serie, anno, ultimo) values (p_serie, y, public._max_numero(p_serie, y) + 1)
  on conflict (serie, anno) do update set ultimo = greatest(k.ultimo, public._max_numero(p_serie, y)) + 1
  returning k.ultimo into n;
  return p_serie || '-' || y || '-' || lpad(n::text, 4, '0');
end $$;

create or replace function public.next_numero() returns text
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  return public._prossimo('LP');
end $$;

create or replace function public.next_numero_pv() returns text
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  return public._prossimo('PV');
end $$;

-- 3) link del preventivo -----------------------------------------------------------------------------
create table if not exists public.prev_shares (
  doc_id text primary key references public.documenti (id) on delete cascade,
  token text not null unique,
  created_at timestamptz not null default now(),
  created_by uuid);
alter table public.prev_shares enable row level security;  -- nessuna policy: solo funzioni e service_role
revoke all on public.prev_shares from public, anon, authenticated;
grant all on public.prev_shares to service_role;

-- evento con IP esplicito (chiamate dall'Edge Function: l'IP del cliente arriva come parametro)
create or replace function public._doc_event_da(p_id text, p_action text, p_channel text, p_to text, p_actor text, p_detail jsonb, p_ip text)
returns void language sql security definer set search_path = public as $$
  insert into public.doc_events (doc_id, action, channel, recipient, actor, actor_id, ip, detail)
  values (p_id, p_action, coalesce(p_channel, ''), left(coalesce(p_to, ''), 500), left(coalesce(p_actor, ''), 200),
          auth.uid(), left(coalesce(p_ip, ''), 100), coalesce(p_detail, '{}'::jsonb));
$$;

create or replace function public._oggi() returns date
language sql stable as $$ select (now() at time zone 'Europe/Rome')::date $$;

-- 4) guard ------------------------------------------------------------------------------------------
create or replace function public.guard_locked() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  mig boolean := coalesce(current_setting('lp.migrazione', true), '') = '2x';
  esito boolean := coalesce(current_setting('lp.esito', true), '') = '1';
begin
  -- v4.15: tipo fisso e numero coerente con la serie
  if new.tipo is distinct from old.tipo and not mig then
    raise exception 'Il tipo del documento non si può cambiare';
  end if;
  if new.tipo = 'preventivo' and coalesce(new.numero, '') <> '' and new.numero !~ '^PV-' then
    raise exception 'Numero non valido per un preventivo';
  end if;
  if new.tipo = 'ordine' and coalesce(new.numero, '') ~ '^PV-' then
    raise exception 'Numero non valido per un ordine';
  end if;
  -- ritorno in bozza: il link di firma si chiude (invariato)
  if new.status = 'bozza' and old.status <> 'bozza' then delete from public.doc_shares where doc_id = new.id; end if;
  -- ordini emessi e firmati (invariato)
  if old.status in ('emesso', 'firmato') and new.status in ('emesso', 'firmato') then
    if (new.payload - 'sign' - 'meta') is distinct from (old.payload - 'sign' - 'meta') or new.hash is distinct from old.hash then
      raise exception 'Documento emesso: il contenuto non può essere modificato';
    end if;
  end if;
  if old.status = 'firmato' and new.status <> 'firmato' then
    raise exception 'Documento firmato dal cliente: crea una revisione';
  end if;
  -- v4.15: ordine annullato (solo da bozza, definitivo)
  if new.status = 'annullato' and old.status <> 'annullato' and (old.status <> 'bozza' or not esito) then
    raise exception 'Si annulla solo un ordine in bozza, con la funzione dedicata';
  end if;
  if old.status = 'annullato' and (new.status <> 'annullato' or (new.payload - 'meta') is distinct from (old.payload - 'meta')) then
    raise exception 'Ordine annullato: non si può modificare';
  end if;
  -- v4.15: preventivi
  if old.tipo = 'preventivo' and old.status <> 'bozza'
     and ((new.payload - 'meta') is distinct from (old.payload - 'meta') or new.hash is distinct from old.hash) then
    raise exception 'Preventivo inviato: il contenuto non può essere modificato, crea una nuova revisione';
  end if;
  if new.tipo = 'preventivo' and new.status is distinct from old.status then
    if old.status in ('accettato', 'rifiutato') then raise exception 'Preventivo chiuso: crea una nuova revisione'; end if;
    if new.status in ('accettato', 'rifiutato') and not esito then
      raise exception 'Accettazione e rifiuto passano dalle funzioni dedicate';
    end if;
    if new.status = 'bozza' then raise exception 'Preventivo inviato: crea una nuova revisione'; end if;
  end if;
  -- v4.15: accettazione, rifiuto e collegamenti solo dalle funzioni dedicate
  if not esito and not mig and
     row(new.accettato_at, new.accettato_da, new.accettato_per, new.accettato_come, new.accettato_hash, new.accettato_ip,
         new.accettato_ua, new.accettato_prova, new.rifiutato_at, new.rifiutato_da, new.rifiutato_come, new.rifiuto_motivo,
         new.preventivo_id, new.ordine_id)
     is distinct from
     row(old.accettato_at, old.accettato_da, old.accettato_per, old.accettato_come, old.accettato_hash, old.accettato_ip,
         old.accettato_ua, old.accettato_prova, old.rifiutato_at, old.rifiutato_da, old.rifiutato_come, old.rifiuto_motivo,
         old.preventivo_id, old.ordine_id) then
    raise exception 'Dati di accettazione e collegamenti modificabili solo dalle funzioni dedicate';
  end if;
  return new;
end $$;

-- inserimenti: niente stati finali né dati di accettazione dall'app. Con un upsert su una riga esistente
-- decide il trigger di modifica (il BEFORE INSERT scatta anche quando l'upsert finisce in modifica).
create or replace function public.documenti_ins_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('lp.esito', true), '') = '1' then return new; end if;
  if exists (select 1 from public.documenti d where d.id = new.id) then return new; end if;
  if new.status in ('accettato', 'rifiutato', 'scaduto', 'annullato') then
    raise exception 'Stato non ammesso per un documento nuovo';
  end if;
  if new.accettato_at is not null or new.rifiutato_at is not null or new.preventivo_id is not null or new.ordine_id is not null
     or new.accettato_come is not null or new.accettato_hash is not null then
    raise exception 'Dati di accettazione e collegamenti modificabili solo dalle funzioni dedicate';
  end if;
  if new.tipo = 'preventivo' and coalesce(new.numero, '') <> '' and new.numero !~ '^PV-' then
    raise exception 'Numero non valido per un preventivo';
  end if;
  if new.tipo = 'ordine' and coalesce(new.numero, '') ~ '^PV-' then
    raise exception 'Numero non valido per un ordine';
  end if;
  return new;
end $$;
drop trigger if exists documenti_ins_guard on public.documenti;
create trigger documenti_ins_guard before insert on public.documenti
  for each row execute function public.documenti_ins_guard();

-- 5) link con PIN solo per gli ordini; nuova azione registrabile dall'app ------------------------------
create or replace function public.create_share(p_id text, p_token text, p_pin text, p_days integer)
returns timestamp with time zone language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare d public.documenti; exp timestamptz;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id;
  if not found then raise exception 'documento non trovato'; end if;
  if not (d.owner = auth.uid() or public.is_team()) then raise exception 'non autorizzato'; end if;
  if d.tipo = 'preventivo' then raise exception 'Il preventivo si condivide con il link senza PIN'; end if;
  if d.status not in ('bozza', 'emesso', 'firmato') then raise exception 'stato non condivisibile'; end if;
  if length(p_token) < 40 then raise exception 'token non valido'; end if;
  if p_pin !~ '^\d{6}$' then raise exception 'PIN non valido'; end if;
  exp := now() + make_interval(days => greatest(1, least(coalesce(p_days, 30), 365)));
  insert into public.doc_shares (doc_id, token, pin_hash, expires, attempts, created_by)
  values (p_id, p_token, extensions.crypt(p_pin, extensions.gen_salt('bf')), exp, 0, auth.uid())
  on conflict (doc_id) do update set token = excluded.token, pin_hash = excluded.pin_hash,
    expires = excluded.expires, attempts = 0, created_by = excluded.created_by, created_at = now();
  perform public._doc_event(p_id, 'link_creato', 'link+pin', '', coalesce(auth.jwt() ->> 'email', ''),
    jsonb_build_object('scade', exp, 'stato', d.status));
  return exp;
end $$;

create or replace function public.log_doc_event(p_id text, p_action text, p_channel text default ''::text,
  p_to text default ''::text, p_detail jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not exists (select 1 from public.documenti d where d.id = p_id
                  and (d.owner = auth.uid() or public.is_team() or public.is_member(d.id))) then
    raise exception 'non autorizzato';
  end if;
  if p_action not in ('email', 'email_eml', 'condivisione', 'pdf', 'link_copiato', 'pin_copiato', 'documento',
                      'firma_cartacea', 'emesso', 'prev_inviato') then
    raise exception 'azione non ammessa';
  end if;
  perform public._doc_event(p_id, p_action, p_channel, p_to, coalesce(auth.jwt() ->> 'email', ''), p_detail);
end $$;

-- 6) preventivi: link, accettazione, rifiuto, scadenza --------------------------------------------------
create or replace function public.prev_link_crea(p_id text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare d public.documenti; tok text;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id for update;
  if not found then raise exception 'documento non trovato'; end if;
  if not (d.owner = auth.uid() or public.is_team()) then raise exception 'non autorizzato'; end if;
  if d.tipo <> 'preventivo' then raise exception 'Non è un preventivo'; end if;
  if d.status <> 'inviato' then raise exception 'Il link si crea per un preventivo inviato (stato attuale: %)', d.status; end if;
  if coalesce(d.hash, '') = '' then raise exception 'Impronta del preventivo mancante'; end if;
  if d.valido_fino is null then
    update public.documenti set valido_fino = public._oggi() + 30 where id = p_id;
    d.valido_fino := public._oggi() + 30;
  end if;
  select s.token into tok from public.prev_shares s where s.doc_id = p_id;
  if tok is null then
    tok := encode(extensions.gen_random_bytes(24), 'hex');
    insert into public.prev_shares (doc_id, token, created_by) values (p_id, tok, auth.uid());
    perform public._doc_event(p_id, 'prev_link_creato', 'link', '', coalesce(auth.jwt() ->> 'email', ''),
      jsonb_build_object('valido_fino', d.valido_fino));
  end if;
  return jsonb_build_object('token', tok, 'valido_fino', d.valido_fino);
end $$;

create or replace function public.prev_link_info(p_id text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.prev_shares;
begin
  if not exists (select 1 from public.documenti where id = p_id and (owner = auth.uid() or public.is_team())) then return null; end if;
  select * into s from public.prev_shares where doc_id = p_id;
  if not found then return null; end if;
  return jsonb_build_object('token', s.token, 'creato', s.created_at);
end $$;

create or replace function public.prev_link_revoca(p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.prev_shares s using public.documenti d
   where s.doc_id = p_id and d.id = p_id and (d.owner = auth.uid() or public.is_team());
  if found then
    perform public._doc_event(p_id, 'prev_link_revocato', 'link', '', coalesce(auth.jwt() ->> 'email', ''), '{}'::jsonb);
  end if;
end $$;

-- scadenza: inviato → scaduto dopo valido_fino (job giornaliero e all'apertura del link)
create or replace function public._prev_scade(p_id text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  update public.documenti set status = 'scaduto', updated_at = now()
   where id = p_id and tipo = 'preventivo' and status = 'inviato' and valido_fino is not null and valido_fino < public._oggi();
  if found then
    perform public._doc_event_da(p_id, 'prev_scaduto', 'sistema', '', 'sistema', '{}'::jsonb, '');
    return true;
  end if;
  return false;
end $$;

create or replace function public._prev_scadenze() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  for r in select id from public.documenti
            where tipo = 'preventivo' and status = 'inviato' and valido_fino is not null and valido_fino < public._oggi() loop
    if public._prev_scade(r.id) then n := n + 1; end if;
  end loop;
  return n;
end $$;

-- accettazione: il preventivo passa ad accettato (impronta della versione accettata) e nasce la bozza di ordine
create or replace function public._prev_accetta(p_id text, p_come text, p_da text, p_per text, p_ip text, p_ua text, p_prova jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d public.documenti; nid text; np jsonb;
begin
  perform set_config('lp.esito', '1', true);
  select * into d from public.documenti where id = p_id for update;
  nid := 'doc_' || (extract(epoch from clock_timestamp()) * 1000)::bigint || '_' || substr(md5(random()::text || p_id), 1, 5);
  np := coalesce(d.payload, '{}'::jsonb) - 'sign' - 'prev';
  np := jsonb_set(np, '{head}', coalesce(np -> 'head', '{}'::jsonb) || jsonb_build_object('numero', ''), true);
  np := jsonb_set(np, '{meta}', jsonb_build_object('daPreventivo',
          jsonb_build_object('id', d.id, 'numero', d.numero, 'hash', d.hash, 'hash_ver', d.hash_ver, 'accettato_at', now())), true);
  insert into public.documenti (id, tipo, status, created_at, updated_at, numero, data, cliente, importo, pay_mode, plan,
                                signed, hash, hash_ver, role, creator, payload, owner, owner_email, preventivo_id)
  values (nid, 'ordine', 'bozza', now(), now(), null, d.data, d.cliente, d.importo, d.pay_mode, d.plan,
          '{"lp": false, "acc": false, "vess": false, "mand": false}'::jsonb, '', '', d.role, d.creator, np,
          d.owner, d.owner_email, d.id);
  update public.documenti
     set status = 'accettato', accettato_at = now(), accettato_da = left(p_da, 200), accettato_per = left(p_per, 300),
         accettato_come = p_come, accettato_hash = d.hash, accettato_ip = left(coalesce(p_ip, ''), 100),
         accettato_ua = left(coalesce(p_ua, ''), 500), accettato_prova = p_prova, ordine_id = nid, updated_at = now()
   where id = d.id;
  perform public._doc_event_da(d.id, 'prev_accettato', case when p_come = 'link_cliente' then 'link' else 'rivenditore' end, '',
    left(p_da, 200), jsonb_build_object('come', p_come, 'per', p_per, 'ordine', nid, 'hash', d.hash, 'ua', left(coalesce(p_ua, ''), 300))
      || coalesce(p_prova, '{}'::jsonb), p_ip);
  perform public._doc_event_da(nid, 'ordine_da_preventivo', 'sistema', '', left(p_da, 200),
    jsonb_build_object('preventivo', d.numero, 'preventivo_id', d.id), p_ip);
  return jsonb_build_object('ok', true, 'status', 'accettato', 'ordine_id', nid);
end $$;

create or replace function public._prev_rifiuta(p_id text, p_come text, p_da text, p_motivo text, p_ip text, p_ua text, p_extra jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform set_config('lp.esito', '1', true);
  update public.documenti
     set status = 'rifiutato', rifiutato_at = now(), rifiutato_da = left(p_da, 200), rifiutato_come = p_come,
         rifiuto_motivo = left(nullif(trim(coalesce(p_motivo, '')), ''), 1000), updated_at = now()
   where id = p_id;
  perform public._doc_event_da(p_id, 'prev_rifiutato', case when p_come = 'link_cliente' then 'link' else 'rivenditore' end, '',
    left(p_da, 200), jsonb_build_object('come', p_come, 'motivo', left(coalesce(p_motivo, ''), 1000), 'ua', left(coalesce(p_ua, ''), 300))
      || coalesce(p_extra, '{}'::jsonb), p_ip);
  return jsonb_build_object('ok', true, 'status', 'rifiutato');
end $$;

-- pagina del cliente (solo Edge Function lp-preventivi, service_role): niente meta, niente dati interni
create or replace function public.prev_apri(p_token text, p_ip text, p_ua text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.prev_shares; d public.documenti;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into s from public.prev_shares where token = p_token;
  if not found then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  perform public._prev_scade(s.doc_id);
  select * into d from public.documenti where id = s.doc_id;
  perform public._doc_event_da(d.id, 'prev_aperto', 'link', '', 'cliente (link)',
    jsonb_build_object('stato', d.status, 'ua', left(coalesce(p_ua, ''), 300)), p_ip);
  return jsonb_build_object('id', d.id, 'numero', d.numero, 'status', d.status, 'hash', d.hash, 'hash_ver', d.hash_ver,
    'payload', coalesce(d.payload, '{}'::jsonb) - 'meta' - 'sign', 'valido_fino', d.valido_fino,
    'accettato_at', d.accettato_at, 'accettato_da', case when d.accettato_come = 'link_cliente' then d.accettato_da end,
    'accettato_come', d.accettato_come, 'rifiutato_at', d.rifiutato_at, 'creator', d.creator);
end $$;

create or replace function public.prev_cliente_esito(p_token text, p_esito text, p_nome text, p_motivo text, p_hash text, p_ip text, p_ua text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.prev_shares; d public.documenti;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into s from public.prev_shares where token = p_token;
  if not found then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  if public._prev_scade(s.doc_id) then return jsonb_build_object('error', 'SCADUTO'); end if;
  select * into d from public.documenti where id = s.doc_id for update;
  if d.status = 'scaduto' then return jsonb_build_object('error', 'SCADUTO'); end if;
  if d.status <> 'inviato' then return jsonb_build_object('error', 'GIA_DECISO', 'status', d.status); end if;
  if p_esito = 'accettato' then
    if length(trim(coalesce(p_nome, ''))) < 3 then return jsonb_build_object('error', 'NOME'); end if;
    if p_hash is distinct from d.hash then return jsonb_build_object('error', 'HASH_DIVERSO'); end if;
    return public._prev_accetta(d.id, 'link_cliente', trim(p_nome), coalesce(d.cliente, ''), p_ip, p_ua, null);
  elsif p_esito = 'rifiutato' then
    return public._prev_rifiuta(d.id, 'link_cliente', coalesce(nullif(trim(coalesce(p_nome, '')), ''), 'cliente (link)'), p_motivo, p_ip, p_ua, null);
  end if;
  return jsonb_build_object('error', 'ESITO_NON_VALIDO');
end $$;

-- dall'app: accettazione o rifiuto per conto del cliente (autore del preventivo o amministratore del team)
create or replace function public.prev_esito(p_id text, p_esito text, p_come text, p_nota text, p_allegato text, p_motivo text, p_hash text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d public.documenti; em text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id for update;
  if not found then raise exception 'documento non trovato'; end if;
  if d.tipo <> 'preventivo' then raise exception 'Non è un preventivo'; end if;
  if not (d.owner = auth.uid() or public.is_admin()) then
    raise exception 'Solo chi ha fatto il preventivo o un amministratore del team può registrare la risposta del cliente';
  end if;
  if d.status not in ('bozza', 'inviato', 'scaduto') then raise exception 'Preventivo già %', d.status; end if;
  if p_esito = 'accettato' then
    if coalesce(d.hash, '') = '' or p_hash is distinct from d.hash then raise exception 'Impronta del preventivo non corrispondente'; end if;
    if coalesce(p_come, '') not in ('telefono', 'email', 'di_persona', 'altro') then raise exception 'Indica come ha accettato il cliente'; end if;
    return public._prev_accetta(d.id, 'rivenditore', em, coalesce(d.cliente, ''), '', '',
      jsonb_build_object('come', p_come, 'nota', left(coalesce(p_nota, ''), 1000), 'allegato', nullif(p_allegato, ''),
        'per_conto_di', case when d.owner is distinct from auth.uid() then d.owner_email end));
  elsif p_esito = 'rifiutato' then
    return public._prev_rifiuta(d.id, 'rivenditore', em, p_motivo, '', '',
      jsonb_build_object('per_conto_di', case when d.owner is distinct from auth.uid() then d.owner_email end));
  end if;
  raise exception 'Esito non valido';
end $$;

-- ordine nato da un preventivo che non va avanti: si annulla (resta nello storico)
create or replace function public.ordine_annulla(p_id text, p_motivo text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.documenti; em text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id for update;
  if not found then raise exception 'documento non trovato'; end if;
  if not (d.owner = auth.uid() or public.is_team()) then raise exception 'non autorizzato'; end if;
  if d.tipo <> 'ordine' or d.status <> 'bozza' or d.preventivo_id is null then
    raise exception 'Si annulla solo una bozza di ordine nata da un preventivo';
  end if;
  perform set_config('lp.esito', '1', true);
  update public.documenti set status = 'annullato', updated_at = now(),
         payload = jsonb_set(coalesce(payload, '{}'::jsonb), '{meta}',
           (case when jsonb_typeof(payload -> 'meta') = 'object' then payload -> 'meta' else '{}'::jsonb end)
           || jsonb_build_object('annullato', jsonb_build_object('at', now(), 'da', em, 'motivo', left(coalesce(p_motivo, ''), 1000))), true)
   where id = p_id;
  perform public._doc_event(p_id, 'ordine_annullato', 'app', '', em, jsonb_build_object('motivo', left(coalesce(p_motivo, ''), 1000)));
  perform public._doc_event(d.preventivo_id, 'ordine_annullato', 'app', '', em,
    jsonb_build_object('ordine_id', p_id, 'motivo', left(coalesce(p_motivo, ''), 1000)));
  return jsonb_build_object('ok', true, 'status', 'annullato');
end $$;

-- 7) conservazione ----------------------------------------------------------------------------------
create or replace function public._conservazione() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare r jsonb; nu int; na int;
begin
  with del as (
    delete from public.documenti d
     where ((d.status = 'bozza' and d.updated_at < now() - interval '12 months')
         or (d.status = 'emesso' and d.updated_at < now() - interval '24 months')
         or (d.tipo = 'preventivo' and d.status in ('rifiutato', 'scaduto') and d.updated_at < now() - interval '24 months')
         or (d.tipo = 'ordine' and d.status = 'annullato' and d.updated_at < now() - interval '24 months'))
       and not exists (select 1 from public.pagamenti x where x.doc_id = d.id)
       and not exists (select 1 from public.incassi x where x.doc_id = d.id)
       and not exists (select 1 from public.fatture x where x.doc_id = d.id)
    returning d.id, d.numero, d.status, d.tipo),
  ev as (delete from public.doc_events e using del where e.doc_id = del.id returning e.id)
  select jsonb_build_object(
           'bozze', count(*) filter (where status = 'bozza'),
           'emessi', count(*) filter (where status = 'emesso'),
           'preventivi', count(*) filter (where tipo = 'preventivo' and status in ('rifiutato', 'scaduto')),
           'annullati', count(*) filter (where status = 'annullato'),
           'numeri', coalesce(jsonb_agg(coalesce(numero, id)), '[]'::jsonb),
           'eventi', (select count(*) from ev))
    into r from del;
  delete from public.utenti_eventi where at < now() - interval '12 months';
  get diagnostics nu = row_count;
  delete from public.audit_log where at < now() - interval '24 months';
  get diagnostics na = row_count;
  r := r || jsonb_build_object('registro_utenti', nu, 'audit_log', na);
  insert into public.audit_log (tabella, operazione, ruolo, dopo) values ('conservazione', 'pulizia', session_user::text, r);
  return r;
end $$;

-- 8) permessi ---------------------------------------------------------------------------------------
revoke all on function public._max_numero(text, int), public._prossimo(text), public._doc_event_da(text, text, text, text, text, jsonb, text),
  public._prev_scade(text), public._prev_scadenze(), public._prev_accetta(text, text, text, text, text, text, jsonb),
  public._prev_rifiuta(text, text, text, text, text, text, jsonb), public.documenti_ins_guard(),
  public.prev_apri(text, text, text), public.prev_cliente_esito(text, text, text, text, text, text, text),
  public.next_numero_pv(), public.prev_link_crea(text), public.prev_link_info(text), public.prev_link_revoca(text),
  public.prev_esito(text, text, text, text, text, text, text), public.ordine_annulla(text, text)
  from public, anon, authenticated;
grant execute on function public.next_numero_pv(), public.prev_link_crea(text), public.prev_link_info(text), public.prev_link_revoca(text),
  public.prev_esito(text, text, text, text, text, text, text), public.ordine_annulla(text, text) to authenticated;
grant execute on function public.prev_apri(text, text, text), public.prev_cliente_esito(text, text, text, text, text, text, text),
  public._prev_scadenze() to service_role;
-- invariati rispetto a prima della patch
revoke all on function public.next_numero(), public.create_share(text, text, text, integer), public.log_doc_event(text, text, text, text, jsonb) from public, anon;
grant execute on function public.next_numero(), public.create_share(text, text, text, integer), public.log_doc_event(text, text, text, text, jsonb) to authenticated;
revoke all on function public._conservazione(), public.guard_locked() from public, anon, authenticated;

-- 9) migrazione delle bozze confermate (09/12/2026) ---------------------------------------------------
do $mig$
declare
  r record; n text;
  elenco text[] := array['LP-2026-0015', 'LP-2026-0016', 'LP-2026-0019', 'LP-2026-0025', 'LP-2026-0027', 'LP-2026-0032', 'LP-2026-0040'];
begin
  perform set_config('lp.migrazione', '2x', true);
  for r in
    select d.* from public.documenti d
     where d.numero = any (elenco) and d.status = 'bozza' and d.tipo = 'ordine'
       and not exists (select 1 from backup.conversioni_2x c where c.doc_id = d.id)
       and coalesce(d.payload -> 'meta' ->> 'revOf', '') = ''
       and not exists (select 1 from public.pagamenti x where x.doc_id = d.id)
       and not exists (select 1 from public.incassi x where x.doc_id = d.id)
       and not exists (select 1 from public.fatture x where x.doc_id = d.id)
       and not exists (select 1 from public.doc_shares x where x.doc_id = d.id)
       and not exists (select 1 from public.doc_events e where e.doc_id = d.id
                        and e.action in ('link_creato', 'link_aperto', 'firma', 'emesso', 'firma_cartacea'))
     order by d.created_at, d.id
  loop
    n := public._prossimo('PV');
    insert into backup.conversioni_2x (doc_id, numero_lp, numero_pv) values (r.id, r.numero, n);
    update public.documenti
       set tipo = 'preventivo', numero = n, updated_at = now(),
           payload = jsonb_set(
             jsonb_set(coalesce(payload, '{}'::jsonb), '{head}', coalesce(payload -> 'head', '{}'::jsonb) || jsonb_build_object('numero', n), true),
             '{meta}', (case when jsonb_typeof(payload -> 'meta') = 'object' then payload -> 'meta' else '{}'::jsonb end)
                       || jsonb_build_object('numeroPrecedente', r.numero), true)
     where id = r.id;
    perform public._doc_event_da(r.id, 'convertito_in_preventivo', 'sistema', '', 'patch 2x',
      jsonb_build_object('da', r.numero, 'a', n), '');
  end loop;
end $mig$;

-- 10) contatori allineati al numero più alto già usato, poi niente doppioni -----------------------------
insert into public.numeratori as k (serie, anno, ultimo)
select s, extract(year from (now() at time zone 'Europe/Rome'))::int, public._max_numero(s, extract(year from (now() at time zone 'Europe/Rome'))::int)
  from unnest(array['LP', 'PV']) s
on conflict (serie, anno) do update set ultimo = greatest(k.ultimo, excluded.ultimo);
create unique index if not exists documenti_numero_uk on public.documenti (numero) where coalesce(numero, '') <> '';

-- 11) scadenze giornaliere (02:40 UTC) ----------------------------------------------------------------
select cron.schedule('lp-preventivi-scadenze', '40 2 * * *', 'select public._prev_scadenze();');

commit;

-- Verifica (attese: tutte true; preventivi 7 in bozza, contatori LP 40 e PV 7)
select
  (select count(*) from public.documenti where tipo = 'preventivo') = 7                                       as preventivi_7,
  (select count(*) from public.documenti where tipo = 'preventivo' and status = 'bozza') = 7                  as in_bozza,
  (select count(*) from backup.conversioni_2x) = 7                                                            as conversioni_7,
  (select ultimo from public.numeratori where serie = 'LP' and anno = 2026) = 40                              as contatore_lp_40,
  (select ultimo from public.numeratori where serie = 'PV' and anno = 2026) = 7                               as contatore_pv_7,
  (select count(*) from public.documenti where tipo = 'ordine' and status = 'bozza') = 0                      as nessuna_bozza_ordine,
  exists (select 1 from pg_indexes where indexname = 'documenti_numero_uk')                                   as indice_numero,
  exists (select 1 from cron.job where jobname = 'lp-preventivi-scadenze')                                    as job_scadenze,
  not has_function_privilege('anon', 'public.prev_apri(text, text, text)', 'execute')                         as prev_apri_chiusa,
  not has_table_privilege('authenticated', 'public.prev_shares', 'select')                                    as prev_shares_chiusa;
