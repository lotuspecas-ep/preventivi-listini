-- =====================================================================
-- Copia Commissioni · patch 3m · livello «Tecnico» ad accessi limitati, Super Admin, eliminazione di un account (app v4.35)
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Dopo la 3l. Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3m_indietro.sql
--
-- Decisioni di Edoardo (15/12/2026):
--   · TECNICO: terzo ruolo del team, un livello sotto il Commerciale. Non vede preventivi, ordini, contratti,
--     pagamenti, incassi, fatture, listino con i prezzi, né gli avvisi di pagamento. Restano suoi Report, Gestionale,
--     segnalazioni, menzioni, profilo; in più una scheda cliente ridotta (indirizzo, referente, telefoni, assistenza
--     registrata a mano) e l'elenco dei prodotti senza prezzi.
--   · «A PORTE CHIUSE»: per un tecnico is_team() risponde falso. Tutto ciò che oggi controlla is_team() (policy,
--     funzioni, lp-pagamenti, lp-email) gli si chiude da solo; gli si riapre solo ciò che è elencato qui sotto,
--     con la funzione nuova is_staff() (team, tecnici compresi). In più una policy restrittiva «no_tecnico»
--     sulle tabelle di vendita: vale anche se in futuro una policy permissiva venisse scritta male.
--   · SUPER ADMIN: livello sopra l'Amministratore (colonna utenti_profilo.super). Solo un Super Admin invita,
--     modifica, sospende o elimina gli utenti DEL TEAM e assegna il livello Super Admin. Gli Amministratori
--     continuano a gestire gli utenti dei Partner e tutto il resto. Non si può togliere l'ultimo Super Admin.
--     Finché non ne esiste nessuno, ogni Amministratore vale come Super Admin (nessun blocco dopo la patch).
--   · ELIMINAZIONE di un account: solo Super Admin, mai sé stessi, mai un altro Super Admin (prima gli si toglie
--     il livello). La esegue lp-accessi; qui ci sono il permesso e la pulizia dei dati personali dell'utente.
--     Documenti, report e registro delle attività restano.
--
-- Compatibilità: l'app v4.34 continua a funzionare con questa patch (per Amministratori e Commerciali non cambia
-- nulla; la gestione degli utenti del team passa ai Super Admin appena ne esiste uno).
-- Prima di modificare copia le definizioni in uso (backup.funzioni_20261215_3m, backup.policies_20261215_3m) e si
-- ferma, senza toccare nulla, se le funzioni in uso non sono quelle attese (2l, 3k, 3l).
-- =====================================================================
begin;

-- 0) PREREQUISITI E FUNZIONI ATTESE ---------------------------------------------------------------------------------
do $chk$
declare r record; v text;
begin
  if to_regprocedure('public.team_colleghi()') is null then raise exception 'Patch 3m: manca la patch 3l (team_colleghi). Niente modificato.'; end if;
  for r in select * from (values
      ('is_team()',                        '963378cd4b8c4e834b07c1779ccefefa'),
      ('_team_solo()',                     'e03f16700f3ba0512e0c8a726fdbc114'),
      ('_notifica_vede(public.notifiche)', '5d63153075014e77699ff5c2564d1e31'),
      ('puo_assegnare(text,text,text)',    'adfd646040e47734fd77618a758fa028'),
      ('puo_gestire_utente(uuid)',         '98968f7aed094a35bfb5b02bf6de6920'),
      ('mio_profilo()',                    '925718fbe9ed653e21adffcf82e4663e'),
      ('utenti_lista()',                   'd6d8535e3a495bbbefab26000085f03c')) as t(f, atteso) loop
    select p.prosrc into v from pg_proc p where p.oid = to_regprocedure('public.' || r.f);
    if v is null then raise exception 'Patch 3m: funzione public.% assente. Niente modificato.', r.f; end if;
    if md5(v) <> r.atteso and v not like '%(3m)%' then
      raise exception 'Patch 3m: public.% in uso non è quella attesa (impronta %). Niente modificato.', r.f, md5(v); end if;
  end loop;
end
$chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261215_3m as
  select p.proname, p.oid::regprocedure::text as firma, pg_get_functiondef(p.oid) as def, now() as at
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname in ('is_team', '_team_solo', '_notifica_vede', 'puo_assegnare', 'puo_gestire_utente', 'mio_profilo', 'utenti_lista');
create table if not exists backup.policies_20261215_3m as
  select schemaname, tablename, policyname, permissive, roles::text[] as roles, cmd, qual, with_check, now() as at
  from pg_policies
  where (schemaname = 'public' and tablename = 'impostazioni' and policyname = 'impostazioni_lettura')
     or (schemaname = 'storage' and tablename = 'objects' and policyname in ('team_file_read', 'team_file_ins', 'team_file_del'));

-- 1) PROFILO: RUOLO «TECNICO» E LIVELLO SUPER ADMIN -------------------------------------------------------------------
alter table public.utenti_profilo add column if not exists super boolean not null default false;
alter table public.utenti_profilo drop constraint if exists utenti_profilo_ruolo_check;
alter table public.utenti_profilo add constraint utenti_profilo_ruolo_check
  check (ruolo in ('admin','commerciale','tecnico','titolare','operatore'));
alter table public.utenti_profilo drop constraint if exists utenti_profilo_ruolo_ck;
alter table public.utenti_profilo add constraint utenti_profilo_ruolo_ck check (
  (tipo = 'team' and ruolo in ('admin','commerciale','tecnico')) or
  (tipo <> 'team' and ruolo in ('titolare','operatore')));

-- il livello Super Admin esiste solo su un amministratore del team; l'ultimo attivo non si toglie, non si
-- declassa, non si sospende e non si elimina (vale anche per le scritture fatte con la chiave di servizio)
create or replace function public._utenti_profilo_super() returns trigger
language plpgsql security definer set search_path = public as $$
declare perde boolean;
begin
  if tg_op = 'INSERT' then
    new.super := coalesce(new.super, false) and new.tipo = 'team' and new.ruolo = 'admin';
    return new;
  end if;
  if tg_op = 'UPDATE' then new.super := coalesce(new.super, false) and new.tipo = 'team' and new.ruolo = 'admin'; end if;
  perde := old.super and not old.sospeso and (tg_op = 'DELETE' or not new.super or new.sospeso);
  if perde and not exists (select 1 from public.utenti_profilo p
                            where p.user_id <> old.user_id and p.super and p.tipo = 'team' and p.ruolo = 'admin' and not p.sospeso) then
    raise exception 'SUPER: deve restare almeno un Super Admin attivo. Assegna prima il livello a un altro amministratore.' using errcode = '42501';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
revoke all on function public._utenti_profilo_super() from public, anon, authenticated;
drop trigger if exists utenti_profilo_super_tg on public.utenti_profilo;
create trigger utenti_profilo_super_tg before insert or update or delete on public.utenti_profilo
  for each row execute function public._utenti_profilo_super();

-- 2) CHI SONO: STAFF, TEAM, TECNICO, SUPER ----------------------------------------------------------------------------
-- staff = account del team non sospeso, tecnici compresi (è la is_team() di prima)
create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((auth.jwt() -> 'app_metadata' ->> 'role') = 'team', false)
     and not exists (select 1 from public.utenti_profilo p where p.user_id = auth.uid() and (p.sospeso or p.tipo <> 'team'))
$$;
create or replace function public.is_tecnico() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_staff() and exists (select 1 from public.utenti_profilo p where p.user_id = auth.uid() and p.ruolo = 'tecnico')
$$;
-- (3m) team = chi vede vendite e pagamenti: lo staff senza i tecnici
create or replace function public.is_team() returns boolean
language sql stable security definer set search_path = public as $$
  /* (3m) un tecnico non è «team»: tutto ciò che controlla is_team() gli resta chiuso */
  select coalesce((auth.jwt() -> 'app_metadata' ->> 'role') = 'team', false)
     and not exists (select 1 from public.utenti_profilo p
                      where p.user_id = auth.uid() and (p.sospeso or p.tipo <> 'team' or p.ruolo = 'tecnico'))
$$;
-- Super Admin: amministratore con il livello; se nessuno lo ha ancora, vale ogni amministratore
create or replace function public.is_super() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin() and (
    exists (select 1 from public.utenti_profilo p where p.user_id = auth.uid() and p.super)
    or not exists (select 1 from public.utenti_profilo p where p.super and p.tipo = 'team' and p.ruolo = 'admin' and not p.sospeso))
$$;
revoke execute on function public.is_staff(), public.is_tecnico(), public.is_team(), public.is_super() from public, anon;
grant execute on function public.is_staff(), public.is_tecnico(), public.is_team(), public.is_super() to authenticated;

-- 3) REPORT E GESTIONALE: APERTI A TUTTO LO STAFF ---------------------------------------------------------------------
create or replace function public._team_solo() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  /* (3m) Report e Gestionale sono anche dei tecnici */
  if auth.uid() is null or not public.is_staff() then
    raise exception 'TEAM: sezione riservata al team Lotus Pecas' using errcode = '42501';
  end if;
end $$;

-- file allegati alle note del report (bucket «team»)
drop policy if exists team_file_read on storage.objects;
create policy team_file_read on storage.objects for select to authenticated
  using (bucket_id = 'team' and (select public.is_staff()) and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.is_admin())));
drop policy if exists team_file_ins on storage.objects;
create policy team_file_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'team' and (select public.is_staff()) and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists team_file_del on storage.objects;
create policy team_file_del on storage.objects for delete to authenticated
  using (bucket_id = 'team' and (select public.is_staff()) and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.is_admin())));

-- impostazioni: il tecnico legge solo la riga «team» (tag, aree, destinatario delle richieste), non quelle di Stripe
drop policy if exists impostazioni_lettura on public.impostazioni;
create policy impostazioni_lettura on public.impostazioni for select to authenticated
  using (public.is_team() or (chiave = 'team' and public.is_staff()));

-- campanella: una menzione arriva anche al tecnico; pagamenti e documenti restano del team (is_team)
create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  /* (3m) */
  select n.autore is distinct from auth.uid() and case
    when n.tipo = 'menzione' then coalesce(n.per = auth.uid(), false) and public.is_staff()
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;

-- 4) SECONDA SERRATURA: IL TECNICO NON TOCCA LE TABELLE DI VENDITA ----------------------------------------------------
-- policy restrittiva: si somma (AND) a qualunque policy permissiva presente o futura
do $nt$ declare t text; begin
  foreach t in array array['documenti','clienti','pagamenti','pagamenti_quote','incassi','fatture','listino_items','listino_sconti',
                           'listino_gruppi','listino_unita','listino_log','audit_log','doc_events','doc_members','doc_shares',
                           'listino_shares','prev_shares','portale_link','portale_eventi','portale_contenuti','partner_utenti','numeratori'] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop policy if exists no_tecnico on public.%I', t);
      execute format('create policy no_tecnico on public.%I as restrictive for all to authenticated using (not (select public.is_tecnico())) with check (not (select public.is_tecnico()))', t);
    end if;
  end loop;
end $nt$;
-- file: al tecnico solo il bucket «team» (allegati delle sue note); niente contratti firmati né allegati dei documenti
drop policy if exists no_tecnico_file on storage.objects;
create policy no_tecnico_file on storage.objects as restrictive for all to authenticated
  using (bucket_id = 'team' or not (select public.is_tecnico())) with check (bucket_id = 'team' or not (select public.is_tecnico()));

-- 5) UTENTI DEL TEAM: LI GESTISCE IL SUPER ADMIN ----------------------------------------------------------------------
create or replace function public.puo_assegnare(p_tipo text, p_ruolo text, p_partner text) returns boolean
language sql stable security definer set search_path = public as $$
  /* (3m) team: solo Super Admin, anche con il ruolo tecnico */
  select case
    when p_tipo = 'team' then public.is_super() and p_ruolo in ('admin','commerciale','tecnico') and p_partner is null
    when p_tipo = 'partner' then p_ruolo in ('titolare','operatore')
         and exists (select 1 from public.clienti c where c.id = p_partner and c.tipo = 'partner')
         and public.puo_gestire_utenti_di(p_partner)
    else false end
$$;
create or replace function public.puo_gestire_utente(p_user uuid) returns boolean
language sql stable security definer set search_path = public, auth as $$
  /* (3m) un account del team lo gestisce solo un Super Admin; gli utenti dei partner come prima */
  select p_user is not null and p_user is distinct from auth.uid() and case
    when exists (select 1 from public.utenti_profilo p where p.user_id = p_user and p.tipo = 'team')
      or exists (select 1 from auth.users u where u.id = p_user and coalesce(u.raw_app_meta_data ->> 'role', '') = 'team')
      then public.is_super()
    else public.is_admin()
      or exists (select 1 from public.partner_utenti pu where pu.user_id = p_user and public.puo_gestire_utenti_di(pu.partner_id)) end
$$;
-- assegnare o togliere il livello Super Admin
create or replace function public.puo_super(p_user uuid, p_on boolean) returns boolean
language sql stable security definer set search_path = public as $$
  select p_user is not null and p_on is not null and public.is_super() and public.mfa_ok()
     and exists (select 1 from public.utenti_profilo p where p.user_id = p_user and p.tipo = 'team' and p.ruolo = 'admin' and not p.sospeso)
     and (p_on or exists (select 1 from public.utenti_profilo p
                           where p.user_id <> p_user and p.super and p.tipo = 'team' and p.ruolo = 'admin' and not p.sospeso))
$$;
create or replace function public.super_imposta(p_user uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare prima boolean;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.puo_super(p_user, p_on) then
    raise exception 'SUPER: operazione non permessa (serve un Super Admin, un amministratore attivo come destinatario e almeno un Super Admin che resta)' using errcode = '42501';
  end if;
  select p.super into prima from public.utenti_profilo p where p.user_id = p_user;
  if prima is distinct from p_on then
    update public.utenti_profilo set super = p_on, updated_at = now(), updated_email = auth.jwt() ->> 'email' where user_id = p_user;
    perform public._utente_evento(p_user, case when p_on then 'super_assegnato' else 'super_tolto' end, null, '{}'::jsonb);
  end if;
  return jsonb_build_object('ok', true, 'super', p_on);
end $$;
-- eliminare un account: Super Admin, mai sé stessi, mai un altro Super Admin
create or replace function public.puo_eliminare_utente(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_user is not null and p_user is distinct from auth.uid() and public.is_super() and public.mfa_ok()
     and not exists (select 1 from public.utenti_profilo p where p.user_id = p_user and p.super)
$$;
-- pulizia dei dati personali di un account eliminato (la chiama lp-accessi con la chiave di servizio, dopo aver
-- eliminato l'account). Restano documenti, report, note e il registro delle attività (con l'email in chiaro nell'evento).
create or replace function public._utente_elimina(p_user uuid, p_da text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pr public.utenti_profilo;
begin
  if p_user is null then raise exception 'utente mancante'; end if;
  select * into pr from public.utenti_profilo where user_id = p_user;
  perform public._utente_evento(p_user, 'account_eliminato', coalesce(p_da, 'sistema'),
    jsonb_build_object('email', pr.email, 'tipo', pr.tipo, 'ruolo', pr.ruolo, 'nome', btrim(coalesce(pr.nome, '') || ' ' || coalesce(pr.cognome, ''))));
  delete from public.partner_utenti where user_id = p_user;
  delete from public.team_utente where user_id = p_user;
  update public.team_dipendenti set user_id = null, updated_at = now() where user_id = p_user;
  delete from public.notifiche_utente where user_id = p_user;
  delete from public.conferme_azioni where user_id = p_user;
  delete from public.menzioni where utente = p_user;
  delete from public.notifiche where per = p_user;
  delete from public.utenti_profilo where user_id = p_user;
  return jsonb_build_object('ok', true, 'email', pr.email);
end $$;
revoke execute on function public.puo_assegnare(text,text,text), public.puo_gestire_utente(uuid), public.puo_super(uuid,boolean),
  public.super_imposta(uuid,boolean), public.puo_eliminare_utente(uuid) from public, anon;
grant execute on function public.puo_assegnare(text,text,text), public.puo_gestire_utente(uuid), public.puo_super(uuid,boolean),
  public.super_imposta(uuid,boolean), public.puo_eliminare_utente(uuid) to authenticated;
revoke all on function public._utente_elimina(uuid,text) from public, anon, authenticated;
grant execute on function public._utente_elimina(uuid,text) to service_role;

-- 6) PROFILO DI CHI ENTRA ED ELENCO UTENTI ----------------------------------------------------------------------------
-- come nella 2l, più: staff, tecnico, super (l'app sceglie cosa mostrare; il divieto resta nel database)
create or replace function public.mio_profilo() returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3m) */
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
    'staff', public.is_staff(), 'tecnico', public.is_tecnico(), 'super', public.is_super(),
    'profilo', jsonb_build_object('nome', pr.nome, 'cognome', pr.cognome, 'telefono', pr.telefono, 'lingua', pr.lingua,
        'tipo', pr.tipo, 'ruolo', pr.ruolo, 'sospeso', pr.sospeso, 'guida_vista', pr.guida_vista, 'dal', pr.created_at, 'super', pr.super),
    'partner', case when pid is null then null else jsonb_build_object(
        'id', c.id, 'ragione', c.ragione, 'livello', c.listino, 'attivo', c.active,
        'parent_id', c.parent_id, 'parent', (select p.ragione from public.clienti p where p.id = c.parent_id)) end,
    'rete', case when c.listino = 'premium' and c.active then coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'ragione', s.ragione, 'livello', s.listino, 'attivo', s.active) order by s.ragione)
        from public.clienti s where s.parent_id = pid and s.tipo = 'partner'), '[]'::jsonb) else '[]'::jsonb end);
end $$;
revoke execute on function public.mio_profilo() from public, anon;
grant execute on function public.mio_profilo() to authenticated;

-- come nella 2l, più il campo «super»
create or replace function public.utenti_lista() returns jsonb
language sql stable security definer set search_path = public, auth as $$
  /* (3m) */
  select coalesce(jsonb_agg(x order by x ->> 'ordine', x ->> 'email'), '[]'::jsonb) from (
    select jsonb_build_object(
      'user_id', u.id, 'email', lower(u.email), 'registrato', true,
      'nome', coalesce(p.nome,''), 'cognome', coalesce(p.cognome,''), 'telefono', coalesce(p.telefono,''),
      'tipo', coalesce(p.tipo, case when coalesce(u.raw_app_meta_data ->> 'role','') = 'team' then 'team' else 'rivenditore' end),
      'ruolo', coalesce(p.ruolo, ''), 'super', coalesce(p.super, false), 'sospeso', coalesce(p.sospeso,false) or coalesce(u.banned_until > now(), false),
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
      'nome','', 'cognome','', 'telefono','', 'tipo','partner', 'ruolo','titolare', 'super', false, 'sospeso', false,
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
revoke execute on function public.utenti_lista() from public, anon;
grant execute on function public.utenti_lista() to authenticated;

-- 7) CIÒ CHE IL TECNICO PUÒ LEGGERE DELLE VENDITE: SOLO QUESTO --------------------------------------------------------
-- scheda cliente ridotta: dove andare e chi chiamare. Niente dati fiscali, IBAN, condizioni, note, documenti.
create or replace function public.clienti_tecnico() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._team_solo();
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', c.id, 'ragione', c.ragione,
      'sede', c.sede, 'cap', c.cap, 'citta', c.citta, 'prov', c.prov,
      'dest', c.dest, 'dest_cap', c.dest_cap, 'dest_citta', c.dest_citta, 'dest_prov', c.dest_prov,
      'referente', c.referente, 'referente2', c.referente2, 'email', c.email, 'emails', c.emails, 'telefoni', c.telefoni,
      'assistenza', c.assistenza) order by lower(c.ragione))
    from public.clienti c where c.tipo = 'finale' and c.active), '[]'::jsonb);
end $$;
-- prodotti del listino senza prezzi, sconti e note
create or replace function public.listino_tecnico() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._team_solo();
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', i.id, 'cat', i.cat, 'gruppo', i.gruppo, 'nome', i.nome, 'contenuto', i.contenuto, 'specs', i.specs,
      'unita', i.unita, 'model', i.model, 'codice', i.codice) order by i.cat, i.gruppo, i.ord, i.nome)
    from public.listino_items i where i.active), '[]'::jsonb);
end $$;
revoke all on function public.clienti_tecnico(), public.listino_tecnico() from public, anon;
grant execute on function public.clienti_tecnico(), public.listino_tecnico() to authenticated;

commit;

-- VERIFICA FINALE (sola lettura) -------------------------------------------------------------------------------------
select 'patch 3m applicata: ' ||
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
     and p.proname in ('is_staff','is_tecnico','is_super','puo_super','super_imposta','puo_eliminare_utente','_utente_elimina','clienti_tecnico','listino_tecnico')) || ' funzioni nuove su 9, ' ||
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
     and p.proname in ('is_team','_team_solo','_notifica_vede','puo_assegnare','puo_gestire_utente','mio_profilo','utenti_lista') and p.prosrc like '%(3m)%') || ' sostituite su 7, ' ||
  (select count(*) from pg_policies where policyname = 'no_tecnico' and schemaname = 'public') || ' tabelle chiuse ai tecnici, ' ||
  (select count(*) from pg_policies where policyname = 'no_tecnico_file' and schemaname = 'storage') || ' regola sui file, ' ||
  'ruolo tecnico ' || (select case when count(*) = 1 then 'ammesso' else 'NON AMMESSO' end from pg_constraint
     where conname = 'utenti_profilo_ruolo_ck' and pg_get_constraintdef(oid) like '%tecnico%') || ', ' ||
  (select count(*) from public.utenti_profilo where super) || ' Super Admin, ' ||
  (select count(*) from public.utenti_profilo where tipo = 'team' and ruolo = 'tecnico') || ' tecnici' as esito;
