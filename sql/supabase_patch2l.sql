-- =====================================================================
-- Copia Commissioni · patch 2l · per l'app v4.2.0
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Eseguire DOPO la 2k (se manca, si ferma subito con un messaggio). Idempotente.
--
-- 1) Utenti e accessi: profilo, tipologia e ruolo di ogni utente
--      Team:    admin (utenti, permessi, listino) · commerciale (vede tutto, listino in lettura)
--      Partner: titolare (gestisce i colleghi e, se Premium, la rete) · operatore
-- 2) Sospensione e cambio di tipologia con effetto immediato sui permessi
-- 3) Attività del profilo (accessi, password, permessi, documenti)
-- 4) Listino modificabile solo dagli amministratori del team
-- 5) Anagrafica: coperture di assistenza registrate a mano
-- Gli utenti del team esistenti diventano amministratori: nessuno perde permessi.
-- =====================================================================

-- 0) PREREQUISITO: la 2k deve essere già eseguita -----------------------
do $$ begin
  if to_regclass('public.partner_utenti') is null or to_regclass('public.listino_sconti') is null
     or not exists (select 1 from pg_proc where proname = 'mio_livello') then
    raise exception 'Esegui prima supabase_patch2k.sql, poi questa patch (manca la 2k: partner, rete e %% del listino).';
  end if;
end $$;

-- 1) PROFILI ----------------------------------------------------------
create table if not exists public.utenti_profilo(
  user_id uuid primary key,
  email text not null,
  tipo text not null default 'rivenditore' check (tipo in ('team','partner','rivenditore')),
  ruolo text not null default 'operatore' check (ruolo in ('admin','commerciale','titolare','operatore')),
  nome text not null default '',
  cognome text not null default '',
  telefono text not null default '',
  lingua text not null default 'it' check (lingua in ('it','en','tr')),
  sospeso boolean not null default false,
  guida_vista boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_email text default (auth.jwt() ->> 'email'),
  updated_email text,
  constraint utenti_profilo_ruolo_ck check (
    (tipo = 'team' and ruolo in ('admin','commerciale')) or
    (tipo <> 'team' and ruolo in ('titolare','operatore')))
);
alter table public.utenti_profilo enable row level security;
revoke all on public.utenti_profilo from anon, authenticated;
grant select, insert, update, delete on public.utenti_profilo to service_role;

create table if not exists public.utenti_eventi(
  id bigint generated always as identity primary key,
  user_id uuid not null,
  at timestamptz not null default now(),
  azione text not null,
  da text,
  dettaglio jsonb not null default '{}'::jsonb
);
create index if not exists utenti_eventi_user_idx on public.utenti_eventi(user_id, at desc);
alter table public.utenti_eventi enable row level security;
revoke all on public.utenti_eventi from anon, authenticated;
grant select, insert on public.utenti_eventi to service_role;

-- profili per gli utenti che esistono già (team → amministratore, partner → titolare)
insert into public.utenti_profilo(user_id, email, tipo, ruolo, nome, cognome, created_email)
select u.id, lower(u.email),
       case when coalesce(u.raw_app_meta_data ->> 'role','') = 'team' then 'team'
            when exists (select 1 from public.partner_utenti pu where pu.user_id = u.id or pu.email = lower(u.email)) then 'partner'
            else 'rivenditore' end,
       case when coalesce(u.raw_app_meta_data ->> 'role','') = 'team' then 'admin' else 'titolare' end,
       coalesce(u.raw_user_meta_data ->> 'nome',''), coalesce(u.raw_user_meta_data ->> 'cognome',''), 'patch 2l'
from auth.users u
where u.email is not null
on conflict (user_id) do nothing;

-- 2) RUOLI E PERMESSI -------------------------------------------------
-- team: ruolo nel token, ma un utente sospeso perde subito i permessi del team
-- (il profilo vince sul token: un utente tolto dal team o sospeso perde subito la vista totale)
create or replace function public.is_team() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((auth.jwt() -> 'app_metadata' ->> 'role') = 'team', false)
     and not exists (select 1 from public.utenti_profilo p where p.user_id = auth.uid() and (p.sospeso or p.tipo <> 'team'))
$$;
create or replace function public.mio_ruolo() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select p.ruolo from public.utenti_profilo p where p.user_id = auth.uid()),
                  case when coalesce((auth.jwt() -> 'app_metadata' ->> 'role') = 'team', false) then 'admin' else 'titolare' end)
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_team() and public.mio_ruolo() = 'admin'
$$;
-- partner di un utente sospeso: niente rete
create or replace function public.mio_partner() returns text
language sql stable security definer set search_path = public as $$
  select pu.partner_id from public.partner_utenti pu
   where (pu.user_id = auth.uid()
          or (pu.user_id is null and pu.email = lower(coalesce(auth.jwt() ->> 'email',''))))
     and not exists (select 1 from public.utenti_profilo p where p.user_id = auth.uid() and p.sospeso)
   order by (pu.user_id is not null) desc limit 1
$$;
-- schede partner e loro accessi: amministratore del team, o titolare Premium sui propri sub-partner
create or replace function public.puo_gestire_partner(p_partner text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin() or (public.mio_livello() = 'premium' and public.mio_ruolo() = 'titolare' and exists (
    select 1 from public.clienti c where c.id = p_partner and c.tipo = 'partner' and c.parent_id = public.mio_partner()))
$$;
-- utenti di un partner: come sopra, più il titolare per i colleghi della propria azienda
create or replace function public.puo_gestire_utenti_di(p_partner text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.puo_gestire_partner(p_partner)
      or (p_partner is not null and p_partner = public.mio_partner() and public.mio_ruolo() = 'titolare')
$$;
-- un utente preciso (mai sé stessi: per sé si usa il profilo)
create or replace function public.puo_gestire_utente(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_user is not null and p_user is distinct from auth.uid() and (
    public.is_admin()
    or exists (select 1 from public.partner_utenti pu where pu.user_id = p_user and public.puo_gestire_utenti_di(pu.partner_id)))
$$;
-- creazione o cambio di tipologia/ruolo: il titolare non crea utenti del team
create or replace function public.puo_assegnare(p_tipo text, p_ruolo text, p_partner text) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when p_tipo = 'team' then public.is_admin() and p_ruolo in ('admin','commerciale') and p_partner is null
    when p_tipo = 'partner' then p_ruolo in ('titolare','operatore')
         and exists (select 1 from public.clienti c where c.id = p_partner and c.tipo = 'partner')
         and public.puo_gestire_utenti_di(p_partner)
    else false end
$$;
revoke execute on function public.is_team(), public.mio_ruolo(), public.is_admin(), public.mio_partner(),
  public.puo_gestire_partner(text), public.puo_gestire_utenti_di(text), public.puo_gestire_utente(uuid),
  public.puo_assegnare(text,text,text) from public, anon;
grant execute on function public.is_team(), public.mio_ruolo(), public.is_admin(), public.mio_partner(),
  public.puo_gestire_partner(text), public.puo_gestire_utenti_di(text), public.puo_gestire_utente(uuid),
  public.puo_assegnare(text,text,text) to authenticated;

-- sub-partner: li crea il titolare del Premium, non l'operatore
create or replace function public.cli_ammesso(p_tipo text, p_listino text, p_parent text) returns boolean
language sql stable security definer set search_path = public as $$
  select case when p_tipo = 'finale' then p_parent is null
              when p_tipo = 'partner' then public.mio_livello() = 'premium' and public.mio_ruolo() = 'titolare'
                                           and p_parent = public.mio_partner() and p_listino in ('standard','pro')
              else false end
$$;

-- 3) PROFILO PERSONALE --------------------------------------------------
create or replace function public._utente_evento(p_user uuid, p_azione text, p_da text, p_dettaglio jsonb)
returns void language sql security definer set search_path = public as $$
  insert into public.utenti_eventi(user_id, azione, da, dettaglio)
  values (p_user, p_azione, coalesce(p_da, auth.jwt() ->> 'email', 'sistema'), coalesce(p_dettaglio,'{}'::jsonb))
$$;
revoke execute on function public._utente_evento(uuid,text,text,jsonb) from public, anon, authenticated;
grant execute on function public._utente_evento(uuid,text,text,jsonb) to service_role;

-- profilo di chi entra (sostituisce quello della 2k: stessi campi, più profilo e ruolo)
create or replace function public.mio_profilo() returns jsonb
language plpgsql security definer set search_path = public as $$
declare em text := lower(coalesce(auth.jwt() ->> 'email','')); pid text; c public.clienti; pr public.utenti_profilo;
        tm boolean := coalesce((auth.jwt() -> 'app_metadata' ->> 'role') = 'team', false);
begin
  if auth.uid() is null then return null; end if;
  if not tm then
    update public.partner_utenti set user_id = auth.uid()
     where email = em and user_id is null
       and not exists (select 1 from public.partner_utenti x where x.user_id = auth.uid());
  end if;
  -- profilo creato al primo accesso se manca (utenti creati da Supabase a mano)
  insert into public.utenti_profilo(user_id, email, tipo, ruolo, created_email)
  values (auth.uid(), em,
          case when tm then 'team' when exists (select 1 from public.partner_utenti where user_id = auth.uid()) then 'partner' else 'rivenditore' end,
          case when tm then 'commerciale' else 'titolare' end, 'primo accesso')
  on conflict (user_id) do nothing;
  select * into pr from public.utenti_profilo where user_id = auth.uid();
  -- il tipo segue l'account: se il team l'ha cambiato, il profilo si allinea
  if pr.tipo = 'team' and not tm then
    update public.utenti_profilo set tipo = case when exists (select 1 from public.partner_utenti where user_id = auth.uid()) then 'partner' else 'rivenditore' end,
      ruolo = 'operatore', updated_at = now() where user_id = auth.uid() returning * into pr;
  elsif pr.tipo <> 'team' and tm then
    update public.utenti_profilo set tipo = 'team', ruolo = 'commerciale', updated_at = now() where user_id = auth.uid() returning * into pr;
  elsif pr.tipo = 'rivenditore' and exists (select 1 from public.partner_utenti where user_id = auth.uid()) then
    update public.utenti_profilo set tipo = 'partner', updated_at = now() where user_id = auth.uid() returning * into pr;
  end if;
  pid := public.mio_partner();
  if pid is not null then select * into c from public.clienti where id = pid; end if;
  return jsonb_build_object('team', public.is_team(), 'email', em, 'admin', public.is_admin(),
    'profilo', jsonb_build_object('nome', pr.nome, 'cognome', pr.cognome, 'telefono', pr.telefono, 'lingua', pr.lingua,
        'tipo', pr.tipo, 'ruolo', pr.ruolo, 'sospeso', pr.sospeso, 'guida_vista', pr.guida_vista, 'dal', pr.created_at),
    'partner', case when pid is null then null else jsonb_build_object(
        'id', c.id, 'ragione', c.ragione, 'livello', c.listino, 'attivo', c.active,
        'parent_id', c.parent_id, 'parent', (select p.ragione from public.clienti p where p.id = c.parent_id)) end,
    'rete', case when c.listino = 'premium' and c.active then coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'ragione', s.ragione, 'livello', s.listino, 'attivo', s.active) order by s.ragione)
        from public.clienti s where s.parent_id = pid and s.tipo = 'partner'), '[]'::jsonb) else '[]'::jsonb end);
end $$;
revoke execute on function public.mio_profilo() from public, anon;
grant execute on function public.mio_profilo() to authenticated;

-- dati personali e impostazioni (solo i propri)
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
    lingua = case when p ->> 'lingua' in ('it','en','tr') then p ->> 'lingua' else lingua end,
    guida_vista = coalesce((p ->> 'guida_vista')::boolean, guida_vista),
    updated_at = now(), updated_email = auth.jwt() ->> 'email'
  where user_id = auth.uid();
  foreach k in array array['nome','cognome','telefono'] loop
    if p ? k and coalesce(btrim(p ->> k),'') is distinct from (to_jsonb(old) ->> k) then cambi := cambi || jsonb_build_object(k, true); end if;
  end loop;
  if cambi <> '{}'::jsonb then perform public._utente_evento(auth.uid(), 'profilo_aggiornato', null, cambi); end if;
end $$;
-- azioni che l'app registra per sé (la password la cambia Supabase, qui resta traccia)
create or replace function public.profilo_evento(p_azione text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if p_azione not in ('password_cambiata','guida_vista','primo_accesso') then raise exception 'azione non ammessa'; end if;
  perform public._utente_evento(auth.uid(), p_azione, null, '{}'::jsonb);
end $$;
revoke execute on function public.profilo_salva(jsonb), public.profilo_evento(text) from public, anon;
grant execute on function public.profilo_salva(jsonb), public.profilo_evento(text) to authenticated;

-- 4) UTENTI E ACCESSI --------------------------------------------------
-- elenco: amministratore del team → tutti; titolare → colleghi e, se Premium, la rete
create or replace function public.utenti_lista() returns jsonb
language sql stable security definer set search_path = public, auth as $$
  select coalesce(jsonb_agg(x order by x ->> 'ordine', x ->> 'email'), '[]'::jsonb) from (
    select jsonb_build_object(
      'user_id', u.id, 'email', lower(u.email), 'registrato', true,
      'nome', coalesce(p.nome,''), 'cognome', coalesce(p.cognome,''), 'telefono', coalesce(p.telefono,''),
      'tipo', coalesce(p.tipo, case when coalesce(u.raw_app_meta_data ->> 'role','') = 'team' then 'team' else 'rivenditore' end),
      'ruolo', coalesce(p.ruolo, ''), 'sospeso', coalesce(p.sospeso,false) or coalesce(u.banned_until > now(), false),
      'partner_id', pu.partner_id, 'ragione', c.ragione, 'livello', c.listino, 'parent', pp.ragione,
      'ultimo_accesso', u.last_sign_in_at, 'creato', u.created_at,
      'primo_accesso', coalesce((u.raw_user_meta_data ->> 'cambio_password')::boolean, false),
      'io', u.id = auth.uid(),
      'ordine', case when coalesce(u.raw_app_meta_data ->> 'role','') = 'team' then '0' else '1'||coalesce(c.ragione,'~') end) as x
    from auth.users u
    left join public.utenti_profilo p on p.user_id = u.id
    left join public.partner_utenti pu on pu.user_id = u.id
    left join public.clienti c on c.id = pu.partner_id
    left join public.clienti pp on pp.id = c.parent_id
    where public.is_admin() or (pu.partner_id is not null and public.puo_gestire_utenti_di(pu.partner_id)) or u.id = auth.uid()
    union all
    -- email abilitate su una scheda partner ma senza account
    select jsonb_build_object('user_id', null, 'email', pu.email, 'registrato', false,
      'nome','', 'cognome','', 'telefono','', 'tipo','partner', 'ruolo','titolare', 'sospeso', false,
      'partner_id', pu.partner_id, 'ragione', c.ragione, 'livello', c.listino, 'parent', pp.ragione,
      'ultimo_accesso', null, 'creato', pu.created_at, 'primo_accesso', false, 'io', false,
      'ordine', '1'||coalesce(c.ragione,'~'))
    from public.partner_utenti pu
    join public.clienti c on c.id = pu.partner_id
    left join public.clienti pp on pp.id = c.parent_id
    where pu.user_id is null and not exists (select 1 from auth.users u2 where lower(u2.email) = pu.email)
      and (public.is_admin() or public.puo_gestire_utenti_di(pu.partner_id))
  ) s
$$;
-- attività di un utente: account e permessi, accessi (registro di Supabase), documenti
create or replace function public.utente_eventi(p_user uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, auth as $$
declare uid uuid := coalesce(p_user, auth.uid()); em text; ev jsonb := '[]'::jsonb; acc jsonb := '[]'::jsonb; doc jsonb := '[]'::jsonb;
begin
  if auth.uid() is null then return '[]'::jsonb; end if;
  if uid <> auth.uid() and not public.puo_gestire_utente(uid) then return '[]'::jsonb; end if;
  select lower(email) into em from auth.users where id = uid;
  select coalesce(jsonb_agg(jsonb_build_object('at', e.at, 'tipo', 'account', 'azione', e.azione, 'da', e.da, 'dettaglio', e.dettaglio) order by e.at desc), '[]'::jsonb)
    into ev from (select * from public.utenti_eventi where user_id = uid order by at desc limit 30) e;
  begin   -- il registro accessi di Supabase può non essere disponibile
    execute $q$ select coalesce(jsonb_agg(jsonb_build_object('at', a.created_at, 'tipo', 'accesso', 'azione', a.payload ->> 'action',
                  'da', a.payload ->> 'actor_username', 'dettaglio', jsonb_build_object('ip', a.ip_address)) order by a.created_at desc), '[]'::jsonb)
                from (select * from auth.audit_log_entries
                       where payload ->> 'actor_id' = $1::text
                         and payload ->> 'action' in ('login','logout','user_updated_password','user_recovery_requested','user_repeated_signup','user_signedup')
                       order by created_at desc limit 20) a $q$ into acc using uid;
  exception when others then acc := '[]'::jsonb; end;
  begin
    select coalesce(jsonb_agg(jsonb_build_object('at', d.at, 'tipo', 'documento', 'azione', d.action, 'da', d.actor,
             'dettaglio', jsonb_build_object('doc', d.doc_id, 'numero', (select numero from public.documenti x where x.id = d.doc_id), 'a', d.recipient)) order by d.at desc), '[]'::jsonb)
      into doc from (select * from public.doc_events where lower(actor) = em order by at desc limit 20) d;
  exception when others then doc := '[]'::jsonb; end;
  return (select coalesce(jsonb_agg(v order by v ->> 'at' desc), '[]'::jsonb)
          from (select v from jsonb_array_elements(ev || acc || doc) v order by v ->> 'at' desc limit 40) t);
end $$;
revoke execute on function public.utenti_lista(), public.utente_eventi(uuid) from public, anon;
grant execute on function public.utenti_lista(), public.utente_eventi(uuid) to authenticated;

-- 5) LISTINO: LO MODIFICA L'AMMINISTRATORE ------------------------------
drop policy if exists listino_items_team on public.listino_items;
drop policy if exists listino_items_select on public.listino_items;
drop policy if exists listino_items_admin on public.listino_items;
create policy listino_items_select on public.listino_items for select to authenticated using (public.is_team());
create policy listino_items_admin on public.listino_items for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists listino_sconti_team on public.listino_sconti;
drop policy if exists listino_sconti_select on public.listino_sconti;
drop policy if exists listino_sconti_admin on public.listino_sconti;
create policy listino_sconti_select on public.listino_sconti for select to authenticated using (public.is_team());
create policy listino_sconti_admin on public.listino_sconti for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- 6) ANAGRAFICA: ASSISTENZA ---------------------------------------------
-- coperture inserite a mano (clienti con contratti precedenti all'app):
-- [{pacchetto, dal, al, note, da, il}]. Quelle dei documenti firmati le calcola l'app.
alter table public.clienti add column if not exists assistenza jsonb not null default '[]'::jsonb;

-- VERIFICA FINALE (sola lettura) ----------------------------------------
select 'profili utente' as controllo, (select count(*)::text from public.utenti_profilo)||' su '||(select count(*)::text from auth.users)||' account' as esito
union all select 'amministratori del team', (select coalesce(string_agg(email, ', ' order by email),'nessuno') from public.utenti_profilo where tipo='team' and ruolo='admin')
union all select 'utenti_profilo / utenti_eventi (RLS)', (select relrowsecurity::text from pg_class where oid='public.utenti_profilo'::regclass)||' / '||(select relrowsecurity::text from pg_class where oid='public.utenti_eventi'::regclass)
union all select 'funzioni v4.2', (select count(distinct proname)::text from pg_proc where proname in ('is_admin','mio_ruolo','puo_gestire_utente','puo_gestire_utenti_di','puo_assegnare','profilo_salva','profilo_evento','utenti_lista','utente_eventi','_utente_evento'))||' di 10'
union all select 'policy listino_items', (select string_agg(policyname, ', ' order by policyname) from pg_policies where schemaname='public' and tablename='listino_items')
union all select 'clienti.assistenza', (select count(*)::text from information_schema.columns where table_schema='public' and table_name='clienti' and column_name='assistenza')||' di 1'
union all select 'grant authenticated su profili/eventi (atteso 0)', (select count(*)::text from information_schema.role_table_grants where table_name in ('utenti_profilo','utenti_eventi') and grantee in ('anon','authenticated'));
