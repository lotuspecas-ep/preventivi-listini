-- =====================================================================
-- Copia Commissioni · patch 3k · Report settimanali e Gestionale del team (app v4.32)
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3k_indietro.sql
--
-- Due sezioni nuove in Home, riservate al team Lotus Pecas (i Partner non le vedono e il database le rifiuta):
--   · REPORT      report settimanali con dettaglio giornaliero, note con priorità, link e allegati (fino a 3 MB),
--                 segnalazioni da registrare su Supsis, promemoria per utente (predefinito venerdì alle 11:00);
--   · GESTIONALE  calendario del team: ferie, permessi, malattia, Legge 104, recuperi, sabati e domeniche lavorati,
--                 straordinari, chiusure aziendali e festività; richieste con approvazione degli amministratori;
--                 conteggio di giorni e ore per le buste paga.
--
-- Decisioni di Edoardo (15/12/2026):
--   · le assenze stanno in UNA sola tabella (team_voci): segnate dal report o dal calendario sono lo stesso dato;
--   · ferie, permessi e recuperi sono visibili a tutto il team; malattia e Legge 104 si registrano sempre, ma ai
--     colleghi compaiono solo come «assente»: il motivo lo leggono l'interessato e gli amministratori;
--   · i report li legge chi li scrive; gli amministratori leggono quelli di tutti;
--   · le richieste le approva o le rifiuta un amministratore.
--
-- Sicurezza: nessuna tabella è leggibile direttamente. Si passa solo dalle funzioni qui sotto, che controllano
-- is_team() e is_admin() a ogni chiamata e nascondono il motivo riservato a chi non deve vederlo.
-- File: bucket privato "team", 3 MB per file, ognuno nella propria cartella (<id utente>/…).
-- Indirizzo e numero a cui mandare le richieste NON sono qui (il repository è pubblico): stanno in
-- impostazioni → chiave "team" e si scrivono dall'app (Gestionale → Impostazioni, solo amministratori).
-- =====================================================================

-- 1) TABELLE ---------------------------------------------------------------------------------------
create table if not exists public.team_dipendenti (
  id uuid primary key default gen_random_uuid(),
  nome text not null,
  cognome text not null default '',
  email text not null default '',
  user_id uuid unique,                                  -- account dell'app collegato (facoltativo)
  orario jsonb not null default '{"1":8,"2":8,"3":8,"4":8,"5":8,"6":0,"7":0}'::jsonb,   -- ore per giorno (1 = lunedì … 7 = domenica)
  attivo boolean not null default true,
  dal date, al date,                                    -- in azienda dal / fino al (facoltativi)
  ordine int not null default 100,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.team_voci (
  id uuid primary key default gen_random_uuid(),
  dipendente_id uuid not null references public.team_dipendenti(id) on delete cascade,
  tipo text not null check (tipo in ('ferie','permesso','malattia','l104','recupero','straordinario','lavorato')),
  dal date not null,
  al date not null,
  ore numeric(5,2) check (ore is null or (ore > 0 and ore <= 24)),   -- ore per giorno; vuoto = giornata intera
  dalle time, alle time,                                             -- fascia oraria, se indicata
  stato text not null default 'richiesta' check (stato in ('richiesta','approvata','rifiutata','annullata')),
  origine text not null default 'richiesta' check (origine in ('richiesta','report','admin','import')),
  nota text not null default '',
  motivo text not null default '',                                   -- motivo del rifiuto
  inviata jsonb not null default '[]'::jsonb,                        -- [{canale, at}] email e WhatsApp partiti
  creato_da uuid, creato_il timestamptz not null default now(),
  deciso_da uuid, deciso_il timestamptz,
  updated_at timestamptz not null default now(),
  constraint team_voci_date_ck check (al >= dal)
);
create index if not exists team_voci_periodo on public.team_voci (dal, al);
create index if not exists team_voci_dip on public.team_voci (dipendente_id, dal);

create table if not exists public.team_chiusure (
  id uuid primary key default gen_random_uuid(),
  dal date not null,
  al date not null,
  titolo text not null,
  tipo text not null default 'chiusura' check (tipo in ('chiusura','festivo')),   -- chiusura = ferie aziendali; festivo = non si lavora, non sono ferie
  created_at timestamptz not null default now(),
  constraint team_chiusure_date_ck check (al >= dal)
);
create index if not exists team_chiusure_periodo on public.team_chiusure (dal, al);

create table if not exists public.team_utente (
  user_id uuid primary key,
  prom_on boolean not null default true,                 -- promemoria del report settimanale
  prom_giorno int not null default 5 check (prom_giorno between 1 and 7),   -- 5 = venerdì
  prom_ora time not null default '11:00',
  updated_at timestamptz not null default now()
);

create table if not exists public.team_report (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  settimana date not null check (extract(isodow from settimana) = 1),   -- il lunedì
  stato text not null default 'bozza' check (stato in ('bozza','inviato')),
  giorni jsonb not null default '{}'::jsonb,              -- {"2026-12-14": {"att": "…"}, …}
  sintesi text not null default '',
  inviato_il timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, settimana)
);

create table if not exists public.team_note (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  settimana date not null check (extract(isodow from settimana) = 1),
  giorno date,
  tipo text not null default 'nota' check (tipo in ('nota','segnalazione')),
  titolo text not null default '',
  testo text not null,
  priorita text not null default 'media' check (priorita in ('alta','media','bassa')),
  link jsonb not null default '[]'::jsonb,                -- [{url, titolo}]
  allegati jsonb not null default '[]'::jsonb,            -- [{path, nome, size, tipo}]
  chiusa boolean not null default false,
  supsis_il timestamptz,                                  -- quando è stato aperto il portale Supsis per registrarla
  supsis_rif text not null default '',                    -- numero o riferimento del ticket su Supsis
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists team_note_utente on public.team_note (user_id, settimana);

do $$ declare t text; begin
  foreach t in array array['team_dipendenti','team_voci','team_chiusure','team_utente','team_report','team_note'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to service_role', t);
  end loop;
end $$;

-- 2) FILE: bucket privato "team" (3 MB per file) -----------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('team', 'team', false, 3145728, array['application/pdf','image/png','image/jpeg','image/webp','image/heic','image/gif','text/plain','text/csv',
  'application/zip','application/msword','application/vnd.ms-excel','application/vnd.ms-powerpoint',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'application/vnd.openxmlformats-officedocument.presentationml.presentation'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists team_file_read on storage.objects;
create policy team_file_read on storage.objects for select to authenticated
  using (bucket_id = 'team' and (select public.is_team()) and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.is_admin())));
drop policy if exists team_file_ins on storage.objects;
create policy team_file_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'team' and (select public.is_team()) and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists team_file_del on storage.objects;
create policy team_file_del on storage.objects for delete to authenticated
  using (bucket_id = 'team' and (select public.is_team()) and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.is_admin())));

-- 3) FUNZIONI DI SERVIZIO ----------------------------------------------------------------------------
create or replace function public._team_solo() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_team() then
    raise exception 'TEAM: sezione riservata al team Lotus Pecas' using errcode = '42501';
  end if;
end $$;

create or replace function public._team_admin() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._team_solo();
  if not public.is_admin() then raise exception 'TEAM: operazione riservata agli amministratori' using errcode = '42501'; end if;
end $$;

create or replace function public._team_lunedi(d date) returns date
language sql immutable as $$ select d - (extract(isodow from d)::int - 1) $$;

-- dipendente come lo vede l'app: email e account solo a chi può (amministratori e interessato)
create or replace function public._team_dip_json(d public.team_dipendenti, p_pieno boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', d.id, 'nome', d.nome, 'cognome', d.cognome, 'orario', d.orario, 'attivo', d.attivo, 'ordine', d.ordine,
           'dal', d.dal, 'al', d.al, 'account', d.user_id is not null, 'io', d.user_id is not distinct from auth.uid() and d.user_id is not null)
      || case when p_pieno then jsonb_build_object('email', d.email, 'user_id', d.user_id) else '{}'::jsonb end
$$;

-- voce del calendario: a chi non può vedere il motivo, malattia e Legge 104 arrivano come «assente»
create or replace function public._team_voce_json(v public.team_voci, p_vede boolean, p_mia boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', v.id, 'dipendente_id', v.dipendente_id, 'tipo', case when p_vede then v.tipo else 'assente' end,
           'dal', v.dal, 'al', v.al, 'ore', v.ore, 'stato', v.stato, 'mia', p_mia)
      || case when p_vede then jsonb_build_object('dalle', to_char(v.dalle, 'HH24:MI'), 'alle', to_char(v.alle, 'HH24:MI'), 'origine', v.origine, 'nota', v.nota,
           'motivo', v.motivo, 'inviata', v.inviata, 'creato_il', v.creato_il, 'deciso_il', v.deciso_il) else '{}'::jsonb end
$$;

-- 4) DIPENDENTI --------------------------------------------------------------------------------------
-- Il mio posto nell'elenco: per account, poi per email, poi per nome (un solo candidato senza account).
-- Con p_crea = true, se non c'è, mi aggiunge.
create or replace function public.team_io(p_crea boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.team_dipendenti; p public.utenti_profilo; u uuid := auth.uid(); em text := lower(coalesce(auth.jwt() ->> 'email', '')); n int;
begin
  perform public._team_solo();
  select * into d from public.team_dipendenti where user_id = u;
  if d.id is null then
    select * into p from public.utenti_profilo where user_id = u;
    if em <> '' then
      update public.team_dipendenti set user_id = u, updated_at = now()
       where id = (select x.id from public.team_dipendenti x where x.user_id is null and lower(x.email) = em order by x.created_at limit 1)
      returning * into d;
    end if;
    if d.id is null and btrim(coalesce(p.nome, '')) <> '' then
      select count(*) into n from public.team_dipendenti x
       where x.user_id is null and lower(btrim(x.nome)) = lower(btrim(p.nome)) and (btrim(x.cognome) = '' or lower(btrim(x.cognome)) = lower(btrim(coalesce(p.cognome, ''))));
      if n = 1 then
        update public.team_dipendenti x set user_id = u, updated_at = now(),
               email = case when x.email = '' then em else x.email end,
               cognome = case when btrim(x.cognome) = '' then btrim(coalesce(p.cognome, '')) else x.cognome end
         where x.user_id is null and lower(btrim(x.nome)) = lower(btrim(p.nome)) and (btrim(x.cognome) = '' or lower(btrim(x.cognome)) = lower(btrim(coalesce(p.cognome, ''))))
        returning * into d;
      end if;
    end if;
    if d.id is null and p_crea then
      insert into public.team_dipendenti (nome, cognome, email, user_id, ordine)
      values (coalesce(nullif(btrim(coalesce(p.nome, '')), ''), split_part(em, '@', 1), 'Senza nome'), btrim(coalesce(p.cognome, '')), em, u,
              (select coalesce(max(ordine), 0) + 10 from public.team_dipendenti))
      returning * into d;
    end if;
  end if;
  return jsonb_build_object('dipendente', case when d.id is null then null else public._team_dip_json(d, true) end, 'admin', public.is_admin());
end $$;

create or replace function public.team_dipendenti_lista() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a boolean;
begin
  perform public._team_solo(); a := public.is_admin();
  return coalesce((select jsonb_agg(public._team_dip_json(d, a or d.user_id is not distinct from auth.uid()) order by d.ordine, d.nome, d.cognome)
    from public.team_dipendenti d where a or d.attivo or d.user_id is not distinct from auth.uid()), '[]'::jsonb);
end $$;

create or replace function public.team_dipendente_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.team_dipendenti; v_id uuid := nullif(p ->> 'id', '')::uuid; v_user uuid := nullif(p ->> 'user_id', '')::uuid; o jsonb := '{}'::jsonb; k text; h numeric;
begin
  perform public._team_admin();
  if btrim(coalesce(p ->> 'nome', '')) = '' then raise exception 'TEAM: scrivi il nome'; end if;
  foreach k in array array['1','2','3','4','5','6','7'] loop
    h := coalesce(nullif(p -> 'orario' ->> k, '')::numeric, case when k in ('6','7') then 0 else 8 end);
    if h < 0 or h > 24 then raise exception 'TEAM: ore giornaliere non valide (da 0 a 24)'; end if;
    o := o || jsonb_build_object(k, h);
  end loop;
  if v_user is not null and exists (select 1 from public.team_dipendenti x where x.user_id = v_user and x.id is distinct from v_id) then
    raise exception 'TEAM: questo account è già collegato a un altro dipendente';
  end if;
  if v_id is null then
    insert into public.team_dipendenti (nome, cognome, email, user_id, orario, attivo, dal, al, ordine)
    values (btrim(p ->> 'nome'), btrim(coalesce(p ->> 'cognome', '')), lower(btrim(coalesce(p ->> 'email', ''))), v_user, o, coalesce((p ->> 'attivo')::boolean, true),
            nullif(p ->> 'dal', '')::date, nullif(p ->> 'al', '')::date,
            coalesce(nullif(p ->> 'ordine', '')::int, (select coalesce(max(ordine), 0) + 10 from public.team_dipendenti)))
    returning * into d;
  else
    update public.team_dipendenti set nome = btrim(p ->> 'nome'), cognome = btrim(coalesce(p ->> 'cognome', '')), email = lower(btrim(coalesce(p ->> 'email', ''))),
           user_id = v_user, orario = o, attivo = coalesce((p ->> 'attivo')::boolean, true), dal = nullif(p ->> 'dal', '')::date, al = nullif(p ->> 'al', '')::date,
           ordine = coalesce(nullif(p ->> 'ordine', '')::int, ordine), updated_at = now()
     where id = v_id returning * into d;
    if d.id is null then raise exception 'TEAM: dipendente non trovato'; end if;
  end if;
  return public._team_dip_json(d, true);
end $$;

-- si elimina solo chi non ha voci in calendario: altrimenti si disattiva (lo storico serve alle buste paga)
create or replace function public.team_dipendente_elimina(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._team_admin();
  if exists (select 1 from public.team_voci where dipendente_id = p_id) then
    raise exception 'TEAM: ha voci in calendario: disattivalo invece di eliminarlo';
  end if;
  delete from public.team_dipendenti where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- 5) CALENDARIO --------------------------------------------------------------------------------------
create or replace function public.team_voci_lista(p_dal date, p_al date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a boolean; u uuid := auth.uid();
begin
  perform public._team_solo(); a := public.is_admin();
  if p_dal is null or p_al is null or p_al < p_dal or p_al - p_dal > 800 then raise exception 'TEAM: periodo non valido'; end if;
  return coalesce((select jsonb_agg(public._team_voce_json(v, a or d.user_id is not distinct from u or v.tipo not in ('malattia','l104'), d.user_id is not distinct from u and d.user_id is not null)
                          order by v.dal, v.creato_il)
    from public.team_voci v join public.team_dipendenti d on d.id = v.dipendente_id
   where v.dal <= p_al and v.al >= p_dal
     and (a or d.user_id is not distinct from u
          -- dei colleghi: solo assenze in corso o richieste; niente straordinari, niente voci rifiutate o annullate
          or (v.stato in ('richiesta','approvata') and v.tipo not in ('straordinario','lavorato')))), '[]'::jsonb);
end $$;

create or replace function public.team_voce_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a boolean; u uuid := auth.uid(); mio uuid; v public.team_voci; old public.team_voci;
  v_id uuid := nullif(p ->> 'id', '')::uuid; v_dip uuid; v_tipo text := coalesce(p ->> 'tipo', '');
  v_dal date := nullif(p ->> 'dal', '')::date; v_al date := nullif(p ->> 'al', '')::date; v_ore numeric := nullif(p ->> 'ore', '')::numeric;
  v_dalle time := nullif(p ->> 'dalle', '')::time; v_alle time := nullif(p ->> 'alle', '')::time; v_stato text; v_or text; conf text;
begin
  perform public._team_solo(); a := public.is_admin();
  select id into mio from public.team_dipendenti where user_id = u;
  if v_id is not null then
    select * into old from public.team_voci where id = v_id;
    if old.id is null then raise exception 'TEAM: voce non trovata'; end if;
    v_dip := old.dipendente_id;
  else
    v_dip := coalesce(nullif(p ->> 'dipendente_id', '')::uuid, mio);
  end if;
  if v_dip is null then raise exception 'TEAM: non sei ancora nell''elenco dei dipendenti'; end if;
  if not a and v_dip is distinct from mio then raise exception 'TEAM: puoi inserire solo le tue voci' using errcode = '42501'; end if;
  if not exists (select 1 from public.team_dipendenti where id = v_dip) then raise exception 'TEAM: dipendente non trovato'; end if;
  if v_tipo not in ('ferie','permesso','malattia','l104','recupero','straordinario','lavorato') then raise exception 'TEAM: tipo non valido'; end if;
  if v_dal is null then raise exception 'TEAM: indica il giorno'; end if;
  v_al := coalesce(v_al, v_dal);
  if v_al < v_dal then raise exception 'TEAM: la data di fine viene prima di quella di inizio'; end if;
  if v_al - v_dal > 92 then raise exception 'TEAM: periodo troppo lungo (al massimo 3 mesi per voce)'; end if;
  if v_ore is not null and (v_ore <= 0 or v_ore > 24) then raise exception 'TEAM: ore non valide'; end if;
  if v_tipo in ('straordinario','lavorato') then
    if v_ore is null then raise exception 'TEAM: indica le ore'; end if;
    v_al := v_dal;
  end if;
  if v_dalle is not null and v_alle is not null and v_alle <= v_dalle then raise exception 'TEAM: l''orario di fine viene prima di quello di inizio'; end if;
  -- chi non è amministratore tocca solo le proprie richieste ancora in attesa (e la propria malattia, che è una comunicazione)
  if v_id is not null and not a and not (old.stato = 'richiesta' or (old.tipo = 'malattia' and v_tipo = 'malattia')) then
    raise exception 'TEAM: questa voce è già stata decisa: per cambiarla chiedi a un amministratore';
  end if;
  -- una sola assenza a giornata intera per giorno
  if v_tipo not in ('straordinario','lavorato') and v_ore is null then
    select to_char(x.dal, 'DD/MM/YYYY') || case when x.al > x.dal then ' – ' || to_char(x.al, 'DD/MM/YYYY') else '' end into conf
      from public.team_voci x
     where x.dipendente_id = v_dip and x.id is distinct from v_id and x.stato in ('richiesta','approvata')
       and x.tipo not in ('straordinario','lavorato') and x.ore is null and x.dal <= v_al and x.al >= v_dal
     order by x.dal limit 1;
    if conf is not null then raise exception 'TEAM: in quel periodo c''è già un''assenza a giornata intera (%)', conf; end if;
  end if;
  v_stato := case when a then case when p ->> 'stato' = 'richiesta' then 'richiesta' else 'approvata' end
                  when v_tipo = 'malattia' then 'approvata' else 'richiesta' end;
  v_or := case when p ->> 'origine' in ('report','richiesta') then p ->> 'origine' when a and p ->> 'origine' in ('admin','import') then p ->> 'origine'
               when a and v_dip is distinct from mio then 'admin' else 'richiesta' end;
  if v_id is null then
    insert into public.team_voci (dipendente_id, tipo, dal, al, ore, dalle, alle, stato, origine, nota, creato_da, deciso_da, deciso_il)
    values (v_dip, v_tipo, v_dal, v_al, v_ore, v_dalle, v_alle, v_stato, v_or, left(coalesce(p ->> 'nota', ''), 1000), u,
            case when v_stato = 'approvata' then u end, case when v_stato = 'approvata' then now() end)
    returning * into v;
  else
    update public.team_voci set tipo = v_tipo, dal = v_dal, al = v_al, ore = v_ore, dalle = v_dalle, alle = v_alle, nota = left(coalesce(p ->> 'nota', ''), 1000),
           stato = case when a then v_stato else stato end,
           deciso_da = case when a and v_stato = 'approvata' and stato <> 'approvata' then u else deciso_da end,
           deciso_il = case when a and v_stato = 'approvata' and stato <> 'approvata' then now() else deciso_il end,
           updated_at = now()
     where id = v_id returning * into v;
  end if;
  return public._team_voce_json(v, true, v.dipendente_id is not distinct from mio);
end $$;

create or replace function public.team_voce_decidi(p_id uuid, p_ok boolean, p_motivo text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare v public.team_voci;
begin
  perform public._team_admin();
  update public.team_voci set stato = case when p_ok then 'approvata' else 'rifiutata' end, motivo = case when p_ok then '' else left(coalesce(p_motivo, ''), 500) end,
         deciso_da = auth.uid(), deciso_il = now(), updated_at = now()
   where id = p_id and stato in ('richiesta','approvata','rifiutata') returning * into v;
  if v.id is null then raise exception 'TEAM: richiesta non trovata'; end if;
  return public._team_voce_json(v, true, false);
end $$;

-- Elimina o annulla. Amministratori: eliminano. Interessato: elimina la propria richiesta in attesa o la propria
-- malattia; un'assenza già approvata e non ancora iniziata diventa «annullata» (resta traccia per chi l'ha approvata).
create or replace function public.team_voce_elimina(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v public.team_voci; mio uuid;
begin
  perform public._team_solo();
  select * into v from public.team_voci where id = p_id;
  if v.id is null then raise exception 'TEAM: voce non trovata'; end if;
  if public.is_admin() then delete from public.team_voci where id = p_id; return jsonb_build_object('ok', true, 'stato', 'eliminata'); end if;
  select id into mio from public.team_dipendenti where user_id = auth.uid();
  if v.dipendente_id is distinct from mio then raise exception 'TEAM: puoi annullare solo le tue voci' using errcode = '42501'; end if;
  if v.stato in ('richiesta','rifiutata','annullata') or v.tipo = 'malattia' then
    delete from public.team_voci where id = p_id; return jsonb_build_object('ok', true, 'stato', 'eliminata');
  end if;
  if v.dal > current_date then
    update public.team_voci set stato = 'annullata', updated_at = now() where id = p_id; return jsonb_build_object('ok', true, 'stato', 'annullata');
  end if;
  raise exception 'TEAM: assenza già iniziata o passata: per toglierla chiedi a un amministratore';
end $$;

-- traccia dell'invio (email o WhatsApp) della richiesta
create or replace function public.team_voce_inviata(p_id uuid, p_canale text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v public.team_voci; mio uuid;
begin
  perform public._team_solo();
  if p_canale not in ('email','whatsapp','posta') then raise exception 'TEAM: canale non valido'; end if;
  select id into mio from public.team_dipendenti where user_id = auth.uid();
  update public.team_voci set inviata = (select coalesce(jsonb_agg(x), '[]'::jsonb) from (select x from jsonb_array_elements(inviata) x order by x ->> 'at' desc limit 19) s)
                                        || jsonb_build_array(jsonb_build_object('canale', p_canale, 'at', now()))
   where id = p_id and (public.is_admin() or dipendente_id is not distinct from mio) returning * into v;
  if v.id is null then raise exception 'TEAM: voce non trovata'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- chiusure aziendali e festività
create or replace function public.team_chiusure_lista() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._team_solo();
  return coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'dal', c.dal, 'al', c.al, 'titolo', c.titolo, 'tipo', c.tipo) order by c.dal) from public.team_chiusure c), '[]'::jsonb);
end $$;

create or replace function public.team_chiusura_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.team_chiusure; v_id uuid := nullif(p ->> 'id', '')::uuid; v_dal date := nullif(p ->> 'dal', '')::date; v_al date := coalesce(nullif(p ->> 'al', '')::date, nullif(p ->> 'dal', '')::date);
  v_tipo text := coalesce(nullif(p ->> 'tipo', ''), 'chiusura');
begin
  perform public._team_admin();
  if v_dal is null or v_al < v_dal then raise exception 'TEAM: date non valide'; end if;
  if v_al - v_dal > 62 then raise exception 'TEAM: periodo troppo lungo (al massimo 2 mesi)'; end if;
  if btrim(coalesce(p ->> 'titolo', '')) = '' then raise exception 'TEAM: scrivi il titolo'; end if;
  if v_tipo not in ('chiusura','festivo') then raise exception 'TEAM: tipo non valido'; end if;
  if v_id is null then
    -- le festività nazionali si aggiungono in blocco: la stessa data con lo stesso tipo non si duplica
    select * into c from public.team_chiusure where dal = v_dal and al = v_al and tipo = v_tipo limit 1;
    if c.id is null then
      insert into public.team_chiusure (dal, al, titolo, tipo) values (v_dal, v_al, left(btrim(p ->> 'titolo'), 120), v_tipo) returning * into c;
    end if;
  else
    update public.team_chiusure set dal = v_dal, al = v_al, titolo = left(btrim(p ->> 'titolo'), 120), tipo = v_tipo where id = v_id returning * into c;
    if c.id is null then raise exception 'TEAM: voce non trovata'; end if;
  end if;
  return jsonb_build_object('id', c.id, 'dal', c.dal, 'al', c.al, 'titolo', c.titolo, 'tipo', c.tipo);
end $$;

create or replace function public.team_chiusura_elimina(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._team_admin();
  delete from public.team_chiusure where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- 6) REPORT ------------------------------------------------------------------------------------------
create or replace function public._team_nota_json(n public.team_note) returns jsonb
language sql stable as $$
  select jsonb_build_object('id', n.id, 'user_id', n.user_id, 'settimana', n.settimana, 'giorno', n.giorno, 'tipo', n.tipo, 'titolo', n.titolo, 'testo', n.testo,
    'priorita', n.priorita, 'link', n.link, 'allegati', n.allegati, 'chiusa', n.chiusa, 'supsis_il', n.supsis_il, 'supsis_rif', n.supsis_rif,
    'created_at', n.created_at, 'updated_at', n.updated_at)
$$;

create or replace function public.team_promemoria(p_user uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare t public.team_utente; v_u uuid := coalesce(p_user, auth.uid());
begin
  perform public._team_solo();
  if v_u is distinct from auth.uid() and not public.is_admin() then raise exception 'TEAM: operazione riservata agli amministratori' using errcode = '42501'; end if;
  select * into t from public.team_utente where user_id = v_u;
  return jsonb_build_object('user_id', v_u, 'on', coalesce(t.prom_on, true), 'giorno', coalesce(t.prom_giorno, 5), 'ora', to_char(coalesce(t.prom_ora, '11:00'::time), 'HH24:MI'));
end $$;

create or replace function public.team_promemoria_salva(p_on boolean, p_giorno int, p_ora text, p_user uuid default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_u uuid := coalesce(p_user, auth.uid()); v_ora time;
begin
  perform public._team_solo();
  if v_u is distinct from auth.uid() and not public.is_admin() then raise exception 'TEAM: operazione riservata agli amministratori' using errcode = '42501'; end if;
  if p_giorno is null or p_giorno < 1 or p_giorno > 7 then raise exception 'TEAM: giorno non valido'; end if;
  if coalesce(p_ora, '') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' then raise exception 'TEAM: ora non valida'; end if;
  v_ora := p_ora::time;
  insert into public.team_utente (user_id, prom_on, prom_giorno, prom_ora) values (v_u, coalesce(p_on, true), p_giorno, v_ora)
  on conflict (user_id) do update set prom_on = excluded.prom_on, prom_giorno = excluded.prom_giorno, prom_ora = excluded.prom_ora, updated_at = now();
  return public.team_promemoria(v_u);
end $$;

-- report di una settimana (il mio; quello di un collega solo per gli amministratori) con note e segnalazioni
create or replace function public.team_report_get(p_settimana date, p_user uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r public.team_report; v_u uuid := coalesce(p_user, auth.uid()); v_s date := public._team_lunedi(p_settimana);
begin
  perform public._team_solo();
  if v_u is distinct from auth.uid() and not public.is_admin() then raise exception 'TEAM: i report dei colleghi li leggono solo gli amministratori' using errcode = '42501'; end if;
  select * into r from public.team_report where user_id = v_u and settimana = v_s;
  return jsonb_build_object('settimana', v_s, 'user_id', v_u, 'mio', v_u is not distinct from auth.uid(),
    'report', case when r.id is null then null else jsonb_build_object('id', r.id, 'stato', r.stato, 'giorni', r.giorni, 'sintesi', r.sintesi, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at) end,
    'note', coalesce((select jsonb_agg(public._team_nota_json(n) order by n.created_at) from public.team_note n where n.user_id = v_u and n.settimana = v_s), '[]'::jsonb));
end $$;

create or replace function public.team_report_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.team_report; u uuid := auth.uid(); v_s date := nullif(p ->> 'settimana', '')::date; v_g jsonb := coalesce(p -> 'giorni', '{}'::jsonb);
  v_stato text := coalesce(nullif(p ->> 'stato', ''), 'bozza'); k text;
begin
  perform public._team_solo();
  if v_s is null or extract(isodow from v_s) <> 1 then raise exception 'TEAM: la settimana parte dal lunedì'; end if;
  if v_stato not in ('bozza','inviato') then raise exception 'TEAM: stato non valido'; end if;
  if jsonb_typeof(v_g) <> 'object' or octet_length(v_g::text) > 200000 then raise exception 'TEAM: contenuto del report non valido o troppo lungo'; end if;
  for k in select jsonb_object_keys(v_g) loop
    if k !~ '^\d{4}-\d{2}-\d{2}$' or k::date < v_s or k::date > v_s + 6 then raise exception 'TEAM: giorno fuori dalla settimana (%)', k; end if;
  end loop;
  insert into public.team_report (user_id, settimana, stato, giorni, sintesi, inviato_il)
  values (u, v_s, v_stato, v_g, left(coalesce(p ->> 'sintesi', ''), 20000), case when v_stato = 'inviato' then now() end)
  on conflict (user_id, settimana) do update set stato = excluded.stato, giorni = excluded.giorni, sintesi = excluded.sintesi,
    inviato_il = case when excluded.stato = 'inviato' then coalesce(public.team_report.inviato_il, now()) else null end, updated_at = now()
  returning * into r;
  return jsonb_build_object('id', r.id, 'stato', r.stato, 'giorni', r.giorni, 'sintesi', r.sintesi, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at);
end $$;

-- elenco dei report in un periodo. Amministratori: tutto il team (con chi manca e il promemoria di ognuno). Gli altri: i propri.
create or replace function public.team_report_elenco(p_dal date, p_al date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a boolean; u uuid := auth.uid();
begin
  perform public._team_solo(); a := public.is_admin();
  if p_dal is null or p_al is null or p_al < p_dal or p_al - p_dal > 800 then raise exception 'TEAM: periodo non valido'; end if;
  return jsonb_build_object(
    'utenti', coalesce((select jsonb_agg(jsonb_build_object('user_id', x.user_id, 'nome', x.nome, 'cognome', x.cognome, 'email', x.email, 'io', x.user_id = u,
          'prom_on', coalesce(t.prom_on, true), 'prom_giorno', coalesce(t.prom_giorno, 5), 'prom_ora', to_char(coalesce(t.prom_ora, '11:00'::time), 'HH24:MI')) order by x.nome, x.cognome)
        from public.utenti_profilo x left join public.team_utente t on t.user_id = x.user_id
       where x.tipo = 'team' and not x.sospeso and (a or x.user_id = u)), '[]'::jsonb),
    'report', coalesce((select jsonb_agg(jsonb_build_object('user_id', r.user_id, 'settimana', r.settimana, 'stato', r.stato, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at,
          'note', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'nota'),
          'alte', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'nota' and n.priorita = 'alta' and not n.chiusa),
          'segnalazioni', (select count(*) from public.team_note n where n.user_id = r.user_id and n.settimana = r.settimana and n.tipo = 'segnalazione')) order by r.settimana desc)
        from public.team_report r where r.settimana between public._team_lunedi(p_dal) and p_al and (a or r.user_id = u)), '[]'::jsonb));
end $$;

create or replace function public.team_nota_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare n public.team_note; u uuid := auth.uid(); v_id uuid := nullif(p ->> 'id', '')::uuid; v_s date := nullif(p ->> 'settimana', '')::date;
  v_tipo text := coalesce(nullif(p ->> 'tipo', ''), 'nota'); v_pr text := coalesce(nullif(p ->> 'priorita', ''), 'media');
  v_link jsonb := coalesce(p -> 'link', '[]'::jsonb); v_all jsonb := coalesce(p -> 'allegati', '[]'::jsonb); x jsonb;
begin
  perform public._team_solo();
  if btrim(coalesce(p ->> 'testo', '')) = '' then raise exception 'TEAM: scrivi il testo'; end if;
  if v_tipo not in ('nota','segnalazione') then raise exception 'TEAM: tipo non valido'; end if;
  if v_pr not in ('alta','media','bassa') then raise exception 'TEAM: priorità non valida'; end if;
  if v_tipo = 'segnalazione' and btrim(coalesce(p ->> 'titolo', '')) = '' then raise exception 'TEAM: dai un titolo alla segnalazione'; end if;
  if jsonb_typeof(v_link) <> 'array' or jsonb_array_length(v_link) > 10 then raise exception 'TEAM: al massimo 10 link'; end if;
  for x in select * from jsonb_array_elements(v_link) loop
    if coalesce(x ->> 'url', '') !~* '^https?://[^\s]+$' or length(x ->> 'url') > 2000 then raise exception 'TEAM: link non valido (deve iniziare con https://)'; end if;
  end loop;
  if jsonb_typeof(v_all) <> 'array' or jsonb_array_length(v_all) > 10 then raise exception 'TEAM: al massimo 10 allegati'; end if;
  for x in select * from jsonb_array_elements(v_all) loop
    if coalesce(x ->> 'path', '') not like u::text || '/%' or (x ->> 'path') like '%..%' then raise exception 'TEAM: allegato non valido'; end if;
    if coalesce((x ->> 'size')::bigint, 0) > 3145728 then raise exception 'TEAM: ogni allegato può pesare al massimo 3 MB'; end if;
  end loop;
  if v_id is null then
    if v_s is null or extract(isodow from v_s) <> 1 then raise exception 'TEAM: la settimana parte dal lunedì'; end if;
    insert into public.team_note (user_id, settimana, giorno, tipo, titolo, testo, priorita, link, allegati, chiusa)
    values (u, v_s, nullif(p ->> 'giorno', '')::date, v_tipo, left(btrim(coalesce(p ->> 'titolo', '')), 200), left(p ->> 'testo', 20000), v_pr, v_link, v_all, coalesce((p ->> 'chiusa')::boolean, false))
    returning * into n;
  else
    update public.team_note set giorno = nullif(p ->> 'giorno', '')::date, titolo = left(btrim(coalesce(p ->> 'titolo', '')), 200), testo = left(p ->> 'testo', 20000),
           priorita = v_pr, link = v_link, allegati = v_all, chiusa = coalesce((p ->> 'chiusa')::boolean, chiusa), updated_at = now()
     where id = v_id and user_id = u returning * into n;
    if n.id is null then raise exception 'TEAM: nota non trovata'; end if;
  end if;
  return public._team_nota_json(n);
end $$;

-- restituisce i file della nota: l'app li toglie dall'archivio
create or replace function public.team_nota_elimina(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare n public.team_note;
begin
  perform public._team_solo();
  delete from public.team_note where id = p_id and user_id = auth.uid() returning * into n;
  if n.id is null then raise exception 'TEAM: nota non trovata'; end if;
  return jsonb_build_object('ok', true, 'allegati', n.allegati);
end $$;

-- la segnalazione è stata portata su Supsis (clic sul link) e, se c'è, il riferimento del ticket
create or replace function public.team_nota_supsis(p_id uuid, p_rif text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare n public.team_note;
begin
  perform public._team_solo();
  update public.team_note set supsis_il = coalesce(supsis_il, now()), supsis_rif = coalesce(left(btrim(p_rif), 80), supsis_rif), updated_at = now()
   where id = p_id and user_id = auth.uid() and tipo = 'segnalazione' returning * into n;
  if n.id is null then raise exception 'TEAM: segnalazione non trovata'; end if;
  return public._team_nota_json(n);
end $$;

-- 7) HOME: i numeri delle due sezioni in una sola chiamata -------------------------------------------
create or replace function public.team_home() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a boolean; u uuid := auth.uid(); mio uuid; oggi date := (now() at time zone 'Europe/Rome')::date; lun date; r public.team_report; t public.team_utente;
begin
  perform public._team_solo(); a := public.is_admin(); lun := public._team_lunedi(oggi);
  select id into mio from public.team_dipendenti where user_id = u;
  select * into r from public.team_report where user_id = u and settimana = lun;
  select * into t from public.team_utente where user_id = u;
  return jsonb_build_object('admin', a, 'dipendente', mio is not null, 'oggi', oggi, 'settimana', lun,
    'report', case when r.id is null then null else jsonb_build_object('stato', r.stato, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at) end,
    -- settimana scorsa: serve al promemoria del lunedì («il report della settimana scorsa non è stato inviato»)
    'report_prec', (select x.stato from public.team_report x where x.user_id = u and x.settimana = lun - 7),
    'promemoria', jsonb_build_object('on', coalesce(t.prom_on, true), 'giorno', coalesce(t.prom_giorno, 5), 'ora', to_char(coalesce(t.prom_ora, '11:00'::time), 'HH24:MI')),
    'note_alte', (select count(*) from public.team_note n where n.user_id = u and n.tipo = 'nota' and n.priorita = 'alta' and not n.chiusa),
    'segn_aperte', (select count(*) from public.team_note n where n.user_id = u and n.tipo = 'segnalazione' and n.supsis_il is null),
    'report_team', case when a then jsonb_build_object(
        'inviati', (select count(*) from public.team_report x join public.utenti_profilo p on p.user_id = x.user_id and p.tipo = 'team' and not p.sospeso where x.settimana = lun and x.stato = 'inviato'),
        'totale', (select count(*) from public.utenti_profilo p where p.tipo = 'team' and not p.sospeso)) end,
    'mie_attesa', (select count(*) from public.team_voci v where v.dipendente_id = mio and v.stato = 'richiesta'),
    'da_approvare', case when a then (select count(*) from public.team_voci v where v.stato = 'richiesta') end,
    'assenti_oggi', coalesce((select jsonb_agg(jsonb_build_object('nome', d.nome, 'cognome', d.cognome, 'ore', v.ore,
          'tipo', case when a or d.user_id is not distinct from u or v.tipo not in ('malattia','l104') then v.tipo else 'assente' end) order by d.ordine, d.nome)
        from public.team_voci v join public.team_dipendenti d on d.id = v.dipendente_id and d.attivo
       where v.stato = 'approvata' and v.tipo in ('ferie','permesso','malattia','l104','recupero') and oggi between v.dal and v.al
         and coalesce((d.orario ->> extract(isodow from oggi)::int::text)::numeric, 0) > 0), '[]'::jsonb),
    'chiusura', (select jsonb_build_object('dal', c.dal, 'al', c.al, 'titolo', c.titolo, 'tipo', c.tipo) from public.team_chiusure c where c.al >= oggi and c.tipo = 'chiusura' order by c.dal limit 1));
end $$;

-- 8) PERMESSI ----------------------------------------------------------------------------------------
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and (p.proname like 'team\_%' or p.proname like '\_team\_%') loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
    execute 'grant execute on function ' || f || ' to service_role';
    if f like 'team\_%' or f like 'public.team\_%' then execute 'grant execute on function ' || f || ' to authenticated'; end if;
  end loop;
end $$;

select 'patch 3k applicata: Report e Gestionale del team (' ||
  (select count(*) from information_schema.tables where table_schema = 'public' and table_name like 'team\_%') || ' tabelle, ' ||
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'team\_%') || ' funzioni, bucket "team" ' ||
  (select case when count(*) = 1 then 'pronto' else 'MANCANTE' end from storage.buckets where id = 'team') || ')' as esito;
