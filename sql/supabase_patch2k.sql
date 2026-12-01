-- =====================================================================
-- Copia Commissioni · patch 2k · per l'app v4.1.0
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Idempotente: si può rieseguire. Eseguire tutto insieme in SQL Editor,
-- PRIMA di pubblicare l'app v4.1.0 (l'app v4.0.0 continua a funzionare).
--
-- 1) Partner: livello, rete del Partner Premium, email di accesso
-- 2) Accessi separati: ogni partner vede solo i propri documenti e clienti,
--    il Premium anche quelli dei suoi sub-partner (in sola lettura)
-- 3) Listino: % di sconto per livello su categoria, sottogruppo e voce,
--    prezzi partner ricalcolati dal database; vista listino per i partner
-- 4) Mittenti: elenco operatori per la vista per mittente/Partner
-- Nessun prezzo partner attuale cambia: le voci che oggi non seguono le %
-- standard ricevono una % personalizzata che riproduce il prezzo esatto.
-- =====================================================================

-- 1) PARTNER E RETE ---------------------------------------------------
alter table public.clienti add column if not exists parent_id text;
do $$ begin
  alter table public.clienti add constraint clienti_parent_fk
    foreign key (parent_id) references public.clienti(id) on delete set null;
exception when duplicate_object then null; end $$;
create index if not exists clienti_parent_idx on public.clienti(parent_id);

-- email con cui un partner entra nell'app (una o più per partner)
create table if not exists public.partner_utenti(
  email text primary key,
  partner_id text not null references public.clienti(id) on delete cascade,
  user_id uuid,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  created_email text default (auth.jwt() ->> 'email'),
  constraint partner_utenti_email_ck check (email = lower(btrim(email)) and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')
);
create index if not exists partner_utenti_partner_idx on public.partner_utenti(partner_id);
create unique index if not exists partner_utenti_user_idx on public.partner_utenti(user_id) where user_id is not null;
alter table public.partner_utenti enable row level security;
-- nessun accesso diretto: solo con le funzioni qui sotto
revoke all on public.partner_utenti from anon, authenticated;
grant select, insert, update, delete on public.partner_utenti to service_role;

-- regole della rete, valide per tutti (team compreso)
create or replace function public.clienti_rete_ck() returns trigger
language plpgsql security definer set search_path = public as $$
declare p public.clienti;
begin
  if new.parent_id = '' then new.parent_id := null; end if;
  if new.parent_id is not null then
    if new.parent_id = new.id then raise exception 'RETE: un partner non può stare nella propria rete'; end if;
    if new.tipo <> 'partner' then raise exception 'RETE: solo un partner può stare nella rete di un Premium'; end if;
    if new.listino not in ('standard','pro') then raise exception 'RETE: nella rete di un Premium stanno solo partner Standard o Pro'; end if;
    select * into p from public.clienti where id = new.parent_id;
    if not found or p.tipo <> 'partner' or p.listino <> 'premium' then raise exception 'RETE: il partner di riferimento deve essere Premium'; end if;
  end if;
  if tg_op = 'UPDATE' and old.listino = 'premium' and new.listino is distinct from 'premium'
     and exists (select 1 from public.clienti c where c.parent_id = new.id) then
    raise exception 'RETE: questo Premium ha dei sub-partner: spostali prima di cambiare livello';
  end if;
  return new;
end $$;
drop trigger if exists clienti_rete on public.clienti;
create trigger clienti_rete before insert or update on public.clienti
  for each row execute function public.clienti_rete_ck();
revoke execute on function public.clienti_rete_ck() from public, anon, authenticated;

-- chi sono: partner dell'utente collegato (null per team e utenti non collegati)
create or replace function public.mio_partner() returns text
language sql stable security definer set search_path = public as $$
  select pu.partner_id from public.partner_utenti pu
   where pu.user_id = auth.uid()
      or (pu.user_id is null and pu.email = lower(coalesce(auth.jwt() ->> 'email','')))
   order by (pu.user_id is not null) desc limit 1
$$;
create or replace function public.mio_livello() returns text
language sql stable security definer set search_path = public as $$
  select c.listino from public.clienti c
   where c.id = public.mio_partner() and c.tipo = 'partner' and c.active
$$;
-- partner visibili: il proprio e, per un Premium, i sub-partner
create or replace function public.rete_partner() returns setof text
language sql stable security definer set search_path = public as $$
  with me as (select c.id, c.listino from public.clienti c where c.id = public.mio_partner() and c.active)
  select id from me
  union
  select c.id from public.clienti c join me on me.listino = 'premium' and c.parent_id = me.id and c.tipo = 'partner'
$$;
-- utenti visibili: sé stesso, i colleghi dello stesso partner, i sub-partner per il Premium
create or replace function public.rete_utenti() returns setof uuid
language sql stable security definer set search_path = public as $$
  select auth.uid() where auth.uid() is not null
  union
  select pu.user_id from public.partner_utenti pu
   where pu.user_id is not null and pu.partner_id in (select public.rete_partner())
$$;
create or replace function public.stesso_partner(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_user is not null and exists (select 1 from public.partner_utenti pu
    where pu.user_id = p_user and pu.partner_id = public.mio_partner())
$$;
-- team, oppure Premium che gestisce un proprio sub-partner
create or replace function public.puo_gestire_partner(p_partner text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_team() or (public.mio_livello() = 'premium' and exists (
    select 1 from public.clienti c where c.id = p_partner and c.tipo = 'partner' and c.parent_id = public.mio_partner()))
$$;
-- che cosa un partner può creare in anagrafica
create or replace function public.cli_ammesso(p_tipo text, p_listino text, p_parent text) returns boolean
language sql stable security definer set search_path = public as $$
  select case when p_tipo = 'finale' then p_parent is null
              when p_tipo = 'partner' then public.mio_livello() = 'premium' and p_parent = public.mio_partner()
                                           and p_listino in ('standard','pro')
              else false end
$$;
revoke execute on function public.mio_partner(), public.mio_livello(), public.rete_partner(), public.rete_utenti(),
  public.stesso_partner(uuid), public.puo_gestire_partner(text), public.cli_ammesso(text,text,text) from public, anon;
grant execute on function public.mio_partner(), public.mio_livello(), public.rete_partner(), public.rete_utenti(),
  public.stesso_partner(uuid), public.puo_gestire_partner(text), public.cli_ammesso(text,text,text) to authenticated;

-- profilo di chi entra; al primo accesso collega l'account alla sua email di partner
create or replace function public.mio_profilo() returns jsonb
language plpgsql security definer set search_path = public as $$
declare em text := lower(coalesce(auth.jwt() ->> 'email','')); pid text; c public.clienti;
begin
  if auth.uid() is null then return null; end if;
  if not public.is_team() then
    update public.partner_utenti set user_id = auth.uid()
     where email = em and user_id is null
       and not exists (select 1 from public.partner_utenti x where x.user_id = auth.uid());
  end if;
  pid := public.mio_partner();
  if pid is not null then select * into c from public.clienti where id = pid; end if;
  return jsonb_build_object('team', public.is_team(), 'email', em,
    'partner', case when pid is null then null else jsonb_build_object(
        'id', c.id, 'ragione', c.ragione, 'livello', c.listino, 'attivo', c.active,
        'parent_id', c.parent_id, 'parent', (select p.ragione from public.clienti p where p.id = c.parent_id)) end,
    'rete', case when c.listino = 'premium' and c.active then coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'ragione', s.ragione, 'livello', s.listino, 'attivo', s.active) order by s.ragione)
        from public.clienti s where s.parent_id = pid and s.tipo = 'partner'), '[]'::jsonb) else '[]'::jsonb end);
end $$;
revoke execute on function public.mio_profilo() from public, anon;
grant execute on function public.mio_profilo() to authenticated;

-- email di accesso di un partner (team, o Premium per i suoi sub-partner)
create or replace function public.partner_accessi(p_partner text) returns jsonb
language sql stable security definer set search_path = public, auth as $$
  select case when public.puo_gestire_partner(p_partner) then coalesce((select jsonb_agg(jsonb_build_object(
      'email', pu.email, 'registrato', u.id is not null, 'confermato', u.email_confirmed_at is not null,
      'ultimo_accesso', u.last_sign_in_at, 'sospeso', coalesce(u.banned_until > now(), false),
      'da', pu.created_email, 'il', pu.created_at) order by pu.email)
    from public.partner_utenti pu left join auth.users u on u.id = pu.user_id
    where pu.partner_id = p_partner), '[]'::jsonb) else '[]'::jsonb end
$$;
create or replace function public.partner_accesso_aggiungi(p_partner text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, auth as $$
declare em text := lower(btrim(coalesce(p_email,''))); u auth.users; altro text;
begin
  if not public.puo_gestire_partner(p_partner) then raise exception 'ACCESSI: non autorizzato'; end if;
  if not exists (select 1 from public.clienti where id = p_partner and tipo = 'partner') then raise exception 'ACCESSI: partner non trovato'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'ACCESSI: email non valida'; end if;
  select * into u from auth.users where lower(email) = em;
  if found and coalesce(u.raw_app_meta_data ->> 'role','') = 'team' then raise exception 'ACCESSI: questa email appartiene al team Lotus Pecas'; end if;
  select partner_id into altro from public.partner_utenti where email = em;
  if altro is not null and altro <> p_partner then raise exception 'ACCESSI: email già usata da un altro partner'; end if;
  insert into public.partner_utenti(email, partner_id, user_id) values (em, p_partner, u.id)
    on conflict (email) do update set user_id = coalesce(public.partner_utenti.user_id, excluded.user_id);
  return jsonb_build_object('email', em, 'registrato', u.id is not null);
end $$;
create or replace function public.partner_accesso_rimuovi(p_partner text, p_email text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.puo_gestire_partner(p_partner) then raise exception 'ACCESSI: non autorizzato'; end if;
  delete from public.partner_utenti where partner_id = p_partner and email = lower(btrim(coalesce(p_email,'')));
end $$;
revoke execute on function public.partner_accessi(text), public.partner_accesso_aggiungi(text,text),
  public.partner_accesso_rimuovi(text,text) from public, anon;
grant execute on function public.partner_accessi(text), public.partner_accesso_aggiungi(text,text),
  public.partner_accesso_rimuovi(text,text) to authenticated;

-- 2) ACCESSI SEPARATI --------------------------------------------------
-- documenti: lettura anche per colleghi dello stesso partner e per il Premium
-- sui sub-partner. La modifica resta al mittente e al team.
-- is_member è usata anche da storico, allegati e copie firmate: vale ovunque.
create or replace function public.is_member(p_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.doc_members where doc_id = p_id and user_id = auth.uid())
      or exists (select 1 from public.documenti d where d.id = p_id and d.owner is distinct from auth.uid()
                   and d.owner in (select public.rete_utenti()))
$$;
revoke execute on function public.is_member(text) from public, anon;
grant execute on function public.is_member(text) to authenticated;

-- copie firmate: anche in lettura per chi vede il documento
drop policy if exists firmati_read on storage.objects;
create policy firmati_read on storage.objects for select to authenticated
  using (bucket_id = 'firmati' and exists (select 1 from public.documenti d
         where d.id = split_part(name, '/', 1) and public.is_member(d.id)));

-- anagrafica: ogni partner vede le proprie schede, il Premium anche quelle della rete
do $$ declare r record; begin
  for r in select policyname from pg_policies where schemaname = 'public' and tablename = 'clienti' loop
    execute format('drop policy %I on public.clienti', r.policyname);
  end loop;
end $$;
create policy clienti_select on public.clienti for select to authenticated using (
  public.is_team() or created_by = auth.uid() or created_by in (select public.rete_utenti())
  or id in (select public.rete_partner()));
create policy clienti_insert on public.clienti for insert to authenticated with check (
  public.is_team() or (created_by = auth.uid() and public.cli_ammesso(tipo, listino, parent_id)));
create policy clienti_update on public.clienti for update to authenticated
  using (public.is_team() or created_by = auth.uid() or public.stesso_partner(created_by)
         or (tipo = 'partner' and public.puo_gestire_partner(id)))
  with check (public.is_team() or ((created_by = auth.uid() or public.stesso_partner(created_by) or public.puo_gestire_partner(id))
         and public.cli_ammesso(tipo, listino, parent_id)));
create policy clienti_delete on public.clienti for delete to authenticated using (
  public.is_team() or (tipo = 'finale' and (created_by = auth.uid() or public.stesso_partner(created_by)))
  or (tipo = 'partner' and public.puo_gestire_partner(id)));

-- chi ha creato la scheda non cambia mai
create or replace function public.clienti_autore() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.created_by := old.created_by;
  return new;
end $$;
drop trigger if exists clienti_autore on public.clienti;
create trigger clienti_autore before update on public.clienti
  for each row execute function public.clienti_autore();
revoke execute on function public.clienti_autore() from public, anon, authenticated;

-- operatori suggeriti per la condivisione: il team vede tutti, gli altri solo la propria rete
create or replace function public.list_operators() returns table(email text)
language sql stable security definer set search_path = public, auth as $$
  select u.email::text from auth.users u
   where u.email_confirmed_at is not null and u.id <> auth.uid() and auth.uid() is not null
     and (public.is_team() or u.id in (select public.rete_utenti()))
   order by u.email
$$;
revoke all on function public.list_operators() from public, anon;
grant execute on function public.list_operators() to authenticated;

-- condivisione con un operatore: fuori dal team, solo dentro la propria rete
create or replace function public.add_member(p_id text, p_email text)
returns text language plpgsql security definer set search_path to 'public','auth' as $function$
declare u auth.users; d public.documenti;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  select * into d from public.documenti where id = p_id;
  if not found then raise exception 'Documento non trovato (salvalo prima di condividerlo)'; end if;
  if not (d.owner = auth.uid() or public.is_team()) then raise exception 'Solo il mittente o il team possono condividere'; end if;
  select * into u from auth.users where lower(email) = lower(trim(p_email)) and email_confirmed_at is not null;
  if not found or not (public.is_team() or u.id in (select public.rete_utenti())) then
    raise exception 'Nessun operatore della tua rete con questa email'; end if;
  if u.id = d.owner then raise exception 'È già il mittente del documento'; end if;
  insert into public.doc_members(doc_id, user_id, email, added_by) values (p_id, u.id, u.email, auth.uid())
  on conflict (doc_id, user_id) do nothing;
  perform public._doc_event(p_id,'operatore_aggiunto','app',u.email,coalesce(auth.jwt() ->> 'email',''),'{}'::jsonb);
  return u.email;
end $function$;

-- mittenti visibili, per la vista per mittente/Partner
create or replace function public.mappa_mittenti() returns jsonb
language sql stable security definer set search_path = public, auth as $$
  select coalesce(jsonb_agg(x order by x ->> 'email'), '[]'::jsonb) from (
    select jsonb_build_object('user_id', u.id, 'email', u.email,
      'team', coalesce(u.raw_app_meta_data ->> 'role','') = 'team',
      'partner_id', pu.partner_id, 'ragione', c.ragione, 'livello', c.listino,
      'parent_id', c.parent_id, 'parent', p.ragione) as x
    from auth.users u
    left join public.partner_utenti pu on pu.user_id = u.id
    left join public.clienti c on c.id = pu.partner_id
    left join public.clienti p on p.id = c.parent_id
    where auth.uid() is not null and (public.is_team() or u.id in (select public.rete_utenti()))
  ) s
$$;
revoke execute on function public.mappa_mittenti() from public, anon;
grant execute on function public.mappa_mittenti() to authenticated;

-- 3) LISTINO: % PER LIVELLO ---------------------------------------------
alter table public.listino_items add column if not exists sc_std  numeric;
alter table public.listino_items add column if not exists sc_pro  numeric;
alter table public.listino_items add column if not exists sc_prem numeric;
do $$ begin
  alter table public.listino_items add constraint listino_items_sc_ck check (
    (sc_std is null or sc_std between 0 and 100) and (sc_pro is null or sc_pro between 0 and 100)
    and (sc_prem is null or sc_prem between 0 and 100));
exception when duplicate_object then null; end $$;

-- % di categoria (gruppo = '') e di sottogruppo
create table if not exists public.listino_sconti(
  cat text not null,
  gruppo text not null default '',
  livello text not null check (livello in ('standard','pro','premium')),
  pct numeric not null check (pct between 0 and 100),
  updated_at timestamptz not null default now(),
  updated_email text default (auth.jwt() ->> 'email'),
  primary key (cat, gruppo, livello)
);
alter table public.listino_sconti enable row level security;
revoke all on public.listino_sconti from anon;
grant select, insert, update, delete on public.listino_sconti to authenticated;
grant select, insert, update, delete on public.listino_sconti to service_role;
drop policy if exists listino_sconti_team on public.listino_sconti;
create policy listino_sconti_team on public.listino_sconti for all to authenticated
  using (public.is_team()) with check (public.is_team());

-- % di partenza confermate: licenze 45/60/75, update e servizi 20/35/50
insert into public.listino_sconti(cat, gruppo, livello, pct, updated_email)
select c, '', l, case when c in ('update','servizi') then
         case l when 'standard' then 20 when 'pro' then 35 else 50 end
       else case l when 'standard' then 45 when 'pro' then 60 else 75 end end, 'patch 2k'
from unnest(array['software','moduli','update','servizi','loof','hardware']) c,
     unnest(array['standard','pro','premium']) l
on conflict do nothing;

-- % effettiva: voce → sottogruppo → categoria
create or replace function public.listino_pct(p_cat text, p_gruppo text, p_liv text, p_item numeric) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(p_item,
    (select s.pct from public.listino_sconti s where s.cat = p_cat and s.gruppo = coalesce(p_gruppo,'')
       and s.gruppo <> '' and s.livello = p_liv),
    (select s.pct from public.listino_sconti s where s.cat = p_cat and s.gruppo = '' and s.livello = p_liv))
$$;

-- voci a sconto: i prezzi partner si calcolano dal prezzo cliente finale.
-- Le voci a fee (iOS, Android) restano come sono.
create or replace function public.listino_calc() returns trigger
language plpgsql security definer set search_path = public as $$
declare p numeric;
begin
  if new.model is distinct from 'sconto' or coalesce(new.prezzo, 0) <= 0 then return new; end if;  -- prezzo da definire: niente calcolo
  p := public.listino_pct(new.cat, new.gruppo, 'standard', new.sc_std);
  if p is not null then new.std := round(new.prezzo * (1 - p / 100), 2); end if;
  p := public.listino_pct(new.cat, new.gruppo, 'pro', new.sc_pro);
  if p is not null then new.pro := round(new.prezzo * (1 - p / 100), 2); end if;
  p := public.listino_pct(new.cat, new.gruppo, 'premium', new.sc_prem);
  if p is not null then new.prem := round(new.prezzo * (1 - p / 100), 2); end if;
  return new;
end $$;
revoke execute on function public.listino_calc() from public, anon, authenticated;

-- prima del trigger: le voci con un prezzo partner diverso dalla % di categoria
-- ricevono una % personalizzata che riproduce esattamente il prezzo attuale
do $$
declare i public.listino_items; liv text; col text; sccol text; cur numeric; def numeric; sc numeric;
begin
  if exists (select 1 from pg_trigger where tgname = 'listino_items_calc') then return; end if;  -- già migrato
  for i in select * from public.listino_items where model = 'sconto' and prezzo > 0 loop
    foreach liv in array array['standard','pro','premium'] loop
      col := case liv when 'standard' then 'std' when 'pro' then 'pro' else 'prem' end;
      sccol := case liv when 'standard' then 'sc_std' when 'pro' then 'sc_pro' else 'sc_prem' end;
      execute format('select ($1).%I', col) into cur using i;
      continue when cur is null;
      def := public.listino_pct(i.cat, i.gruppo, liv, null);
      continue when def is not null and round(i.prezzo * (1 - def / 100), 2) = cur;
      sc := round((1 - cur / i.prezzo) * 100, 6);
      if round(i.prezzo * (1 - sc / 100), 2) <> cur then sc := (1 - cur / i.prezzo) * 100; end if;
      if sc < 0 or sc > 100 then continue; end if;   -- prezzo partner sopra il listino: resta manuale
      execute format('update public.listino_items set %I = $1 where id = $2', sccol) using sc, i.id;
    end loop;
  end loop;
end $$;

drop trigger if exists listino_items_calc on public.listino_items;
create trigger listino_items_calc before insert or update on public.listino_items
  for each row execute function public.listino_calc();

-- quando cambia una % di categoria o sottogruppo, si ricalcolano le voci interessate
create or replace function public.listino_sconti_apply() returns trigger
language plpgsql security definer set search_path = public as $$
declare c text := coalesce(new.cat, old.cat); g text := coalesce(new.gruppo, old.gruppo);
begin
  update public.listino_items set prezzo = prezzo
   where model = 'sconto' and cat = c and (g = '' or gruppo = g);
  return null;
end $$;
drop trigger if exists listino_sconti_apply on public.listino_sconti;
create trigger listino_sconti_apply after insert or update or delete on public.listino_sconti
  for each row execute function public.listino_sconti_apply();
revoke execute on function public.listino_sconti_apply() from public, anon, authenticated;

-- la tabella del listino resta del solo team: i partner leggono con listino_partner(),
-- che mostra solo i livelli che competono (altrimenti un Standard vedrebbe i prezzi Premium)
do $$ declare r record; begin
  for r in select policyname from pg_policies where schemaname = 'public' and tablename = 'listino_items' loop
    execute format('drop policy %I on public.listino_items', r.policyname);
  end loop;
end $$;
alter table public.listino_items enable row level security;
create policy listino_items_team on public.listino_items for all to authenticated
  using (public.is_team()) with check (public.is_team());

-- listino per chi entra come partner: prezzo cliente finale e solo i livelli
-- che gli competono (il Premium vede anche Standard e Pro, a cui comprano i suoi sub-partner)
create or replace function public.listino_partner() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare liv text := public.mio_livello();
begin
  if liv is null or liv not in ('standard','pro','premium') then return jsonb_build_object('error','NON_PARTNER'); end if;
  return jsonb_build_object('livello', liv, 'stamp', public.listino_stamp(),
    'items', coalesce((select jsonb_agg(jsonb_build_object(
        'id', i.id, 'cat', i.cat, 'gruppo', i.gruppo, 'nome', i.nome, 'contenuto', i.contenuto, 'specs', i.specs,
        'unita', i.unita, 'model', i.model, 'ord', i.ord, 'prezzo', i.prezzo, 'fee_pct', i.fee_pct, 'active', true,
        'std',  case when liv in ('standard','premium') then i.std end,
        'pro',  case when liv in ('pro','premium') then i.pro end,
        'prem', case when liv = 'premium' then i.prem end)
      order by i.cat, i.gruppo, i.ord, i.nome) from public.listino_items i where i.active), '[]'::jsonb));
end $$;
revoke execute on function public.listino_partner() from public, anon;
grant execute on function public.listino_partner() to authenticated;

-- allinea i prezzi delle voci a sconto alle % (quelle già diverse hanno la % personalizzata)
update public.listino_items set prezzo = prezzo where model = 'sconto';

-- VERIFICA FINALE (sola lettura) ----------------------------------------
select 'partner_utenti (RLS attiva)' as controllo, (select relrowsecurity::text from pg_class where oid = 'public.partner_utenti'::regclass) as esito
union all select 'clienti.parent_id', (select count(*)::text from information_schema.columns where table_schema='public' and table_name='clienti' and column_name='parent_id')||' di 1'
union all select 'policy clienti', (select string_agg(policyname, ', ' order by policyname) from pg_policies where schemaname='public' and tablename='clienti')
union all select '% di categoria', (select count(*)::text from public.listino_sconti where gruppo = '')||' (attese 18)'
union all select 'voci con % personalizzata', (select count(*)::text from public.listino_items where coalesce(sc_std, sc_pro, sc_prem) is not null)
union all select 'voci a sconto senza prezzo partner', (select count(*)::text from public.listino_items where model='sconto' and active and (std is null or pro is null or prem is null))
union all select 'funzioni v4.1', (select count(distinct proname)::text from pg_proc where proname in ('mio_profilo','mio_partner','mio_livello','rete_partner','rete_utenti','listino_partner','listino_pct','mappa_mittenti','partner_accessi','partner_accesso_aggiungi','partner_accesso_rimuovi','puo_gestire_partner'))||' di 12'
union all select 'policy listino_items', (select string_agg(policyname, ', ' order by policyname) from pg_policies where schemaname='public' and tablename='listino_items')
union all select 'grant authenticated su partner_utenti (atteso 0)', (select count(*)::text from information_schema.role_table_grants where table_name='partner_utenti' and grantee in ('anon','authenticated'));
