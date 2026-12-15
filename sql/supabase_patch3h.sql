-- =====================================================================
-- Copia Commissioni · patch 3h · Notifiche (app v4.29)
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf)
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3h_indietro.sql
--
-- Prima (v4.22) ogni browser confrontava da solo i pagamenti con l'ultima situazione vista sul dispositivo:
-- con due schede aperte o due dispositivi lo stesso pagamento compariva più volte (es. AM NAILS, € 68,32).
-- Ora le notifiche nascono una sola volta nel database, quando il dato cambia:
--   · pagamenti e pagamenti_quote: incassato in aumento → «Pagamento ricevuto»; passaggio ad «Addebito in corso»
--     → «Addebito SEPA avviato»; passaggio a «Non riuscito» → «Pagamento non riuscito»;
--   · documenti: ordine firmato, preventivo accettato o rifiutato.
-- Ogni notifica ha una chiave unica (un pagamento = una notifica). Per ogni utente il database ricorda fin dove
-- ha già mostrato l'avviso a comparsa (una volta sola, anche con più schede o dispositivi) e fin dove ha letto
-- (contatore della campanella).
-- Chi vede cosa: pagamenti e addebiti solo il team (come oggi); firme ed esiti dei preventivi il team e chi vede il
-- documento (titolare o rete del partner). Chi ha fatto la modifica non riceve la propria notifica.
-- I trigger non bloccano mai la scrittura del pagamento: un errore nella notifica viene ignorato.
-- =====================================================================

-- 1) TABELLE ---------------------------------------------------------------------------------------
create table if not exists public.notifiche (
  id         bigint generated always as identity primary key,
  at         timestamptz not null default now(),
  tipo       text not null,       -- pagamento | sepa | pagamento_ko | firmato | accettato | rifiutato
  doc_id     text references public.documenti(id) on delete cascade,
  quota      integer,
  importo_c  bigint,
  cliente    text,
  numero     text,
  voce       text,
  metodo     text,
  autore     uuid,                -- chi ha fatto la modifica (null = cliente o Stripe): a lui la notifica non serve
  chiave     text not null unique
);
alter table public.notifiche add column if not exists autore uuid;
create index if not exists notifiche_at_idx on public.notifiche(at desc);
create index if not exists notifiche_doc_idx on public.notifiche(doc_id);
create table if not exists public.notifiche_utente (
  user_id        uuid primary key,
  letto_fino     bigint not null default 0,
  mostrato_fino  bigint not null default 0,
  updated_at     timestamptz not null default now()
);
alter table public.notifiche enable row level security;
alter table public.notifiche_utente enable row level security;
revoke all on public.notifiche, public.notifiche_utente from anon, authenticated;
grant select, insert, update, delete on public.notifiche, public.notifiche_utente to service_role;

-- storico iniziale: gli incassi Stripe già arrivati entrano come notifiche già lette (solo alla prima esecuzione),
-- così la schermata Notifiche non parte vuota e gli stessi importi non tornano mai come nuovi
do $$ begin
  if not exists (select 1 from public.notifiche_utente) then
    insert into public.notifiche (at, tipo, doc_id, importo_c, cliente, numero, voce, metodo, chiave)
    select p.updated_at, 'pagamento', p.doc_id, p.incassato_c, d.cliente, d.numero, 'Incassato fino all''attivazione', p.metodo, 'pag|p|' || p.doc_id || '|' || p.incassato_c
      from public.pagamenti p join public.documenti d on d.id = p.doc_id where p.incassato_c > 0 order by p.updated_at
    on conflict (chiave) do nothing;
    if to_regclass('public.pagamenti_quote') is not null then
      insert into public.notifiche (at, tipo, doc_id, quota, importo_c, cliente, numero, voce, metodo, chiave)
      select coalesce(q.incassato_il, q.updated_at, now()), 'pagamento', q.doc_id, q.quota, q.incassato_c, d.cliente, d.numero, q.voce, q.metodo,
             'pag|q|' || q.doc_id || '|' || q.quota || '|' || q.incassato_c
        from public.pagamenti_quote q join public.documenti d on d.id = q.doc_id where q.incassato_c > 0
       order by coalesce(q.incassato_il, q.updated_at)
      on conflict (chiave) do nothing;
    end if;
  end if;
end $$;

-- 2) CREAZIONE (dai trigger) ----------------------------------------------------------------------
create or replace function public._notifica(p_tipo text, p_doc text, p_quota int, p_imp bigint, p_voce text, p_metodo text, p_chiave text) returns void
language plpgsql security definer set search_path = public as $$
declare d public.documenti;
begin
  select * into d from public.documenti where id = p_doc;
  insert into public.notifiche (tipo, doc_id, quota, importo_c, cliente, numero, voce, metodo, autore, chiave)
  values (p_tipo, p_doc, p_quota, p_imp, d.cliente, d.numero, nullif(p_voce, ''), nullif(p_metodo, ''), auth.uid(), p_chiave)
  on conflict (chiave) do nothing;
exception when others then
  raise warning 'notifica non creata (%): %', p_chiave, sqlerrm;   -- mai bloccare il pagamento
end $$;

-- pagamenti (link unico del documento e canoni Stripe)
create or replace function public.notifiche_pagamenti_tr() returns trigger
language plpgsql security definer set search_path = public as $$
declare prima bigint := case when tg_op = 'INSERT' then 0 else coalesce(old.incassato_c, 0) end;
        st0 text := case when tg_op = 'INSERT' then null else old.stato end;
begin
  if coalesce(new.incassato_c, 0) > prima then
    perform public._notifica('pagamento', new.doc_id, null, new.incassato_c - prima,
      case when prima > 0 then 'Canone' else null end, new.metodo, 'pag|p|' || new.doc_id || '|' || new.incassato_c);
  elsif new.stato = 'in_elaborazione' and st0 is distinct from 'in_elaborazione' then
    perform public._notifica('sepa', new.doc_id, null, null, null, new.metodo, 'sepa|p|' || new.doc_id || '|' || coalesce(new.incassato_c, 0));
  elsif new.stato = 'fallito' and st0 is distinct from 'fallito' then
    perform public._notifica('pagamento_ko', new.doc_id, null, null, null, new.metodo,
      'ko|p|' || new.doc_id || '|' || coalesce(new.incassato_c, 0) || '|' || to_char(now(), 'YYYYMMDD'));
  end if;
  return new;
exception when others then
  raise warning 'notifiche_pagamenti_tr: %', sqlerrm; return new;
end $$;
drop trigger if exists notifiche_pagamenti on public.pagamenti;
create trigger notifiche_pagamenti after insert or update of incassato_c, stato on public.pagamenti
  for each row execute function public.notifiche_pagamenti_tr();

-- pagamenti_quote (link per rata, patch 3b)
create or replace function public.notifiche_quote_tr() returns trigger
language plpgsql security definer set search_path = public as $$
declare prima bigint := case when tg_op = 'INSERT' then 0 else coalesce(old.incassato_c, 0) end;
        st0 text := case when tg_op = 'INSERT' then null else old.stato end;
        k text := new.doc_id || '|' || new.quota || '|' || coalesce(new.incassato_c, 0);
begin
  if coalesce(new.incassato_c, 0) > prima then
    perform public._notifica('pagamento', new.doc_id, new.quota, new.incassato_c - prima, new.voce, new.metodo, 'pag|q|' || k);
  elsif new.stato = 'in_elaborazione' and st0 is distinct from 'in_elaborazione' then
    perform public._notifica('sepa', new.doc_id, new.quota, new.importo_c, new.voce, new.metodo, 'sepa|q|' || k);
  elsif new.stato = 'fallito' and st0 is distinct from 'fallito' then
    perform public._notifica('pagamento_ko', new.doc_id, new.quota, new.importo_c, new.voce, new.metodo, 'ko|q|' || k || '|' || to_char(now(), 'YYYYMMDD'));
  end if;
  return new;
exception when others then
  raise warning 'notifiche_quote_tr: %', sqlerrm; return new;
end $$;
do $$ begin
  if to_regclass('public.pagamenti_quote') is not null then
    execute 'drop trigger if exists notifiche_quote on public.pagamenti_quote';
    execute 'create trigger notifiche_quote after insert or update of incassato_c, stato on public.pagamenti_quote for each row execute function public.notifiche_quote_tr()';
  end if;
end $$;

-- documenti: ordine firmato, preventivo accettato o rifiutato
create or replace function public.notifiche_documenti_tr() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status is distinct from old.status and (
       (new.tipo = 'ordine' and new.status = 'firmato')
    or (new.tipo = 'preventivo' and new.status in ('accettato', 'rifiutato'))) then
    perform public._notifica(new.status, new.id, null, null, null, null, 'doc|' || new.id || '|' || new.status);
  end if;
  return new;
exception when others then
  raise warning 'notifiche_documenti_tr: %', sqlerrm; return new;
end $$;
drop trigger if exists notifiche_documenti on public.documenti;
create trigger notifiche_documenti after update of status on public.documenti
  for each row execute function public.notifiche_documenti_tr();

-- 3) LETTURA (utenti collegati) -------------------------------------------------------------------
create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  select n.autore is distinct from auth.uid() and case
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;
create or replace function public._notifica_json(n public.notifiche, p_letto bigint) returns jsonb
language sql stable set search_path = public as $$
  select jsonb_build_object('id', n.id, 'at', n.at, 'tipo', n.tipo, 'doc_id', n.doc_id, 'quota', n.quota, 'importo_c', n.importo_c,
    'cliente', n.cliente, 'numero', n.numero, 'voce', n.voce, 'metodo', n.metodo, 'letta', n.id <= p_letto)
$$;
-- il primo accesso parte da adesso: nessuna valanga di vecchi avvisi
create or replace function public._notifiche_stato() returns public.notifiche_utente
language plpgsql security definer set search_path = public as $$
declare s public.notifiche_utente; m bigint;
begin
  select * into s from public.notifiche_utente where user_id = auth.uid() for update;
  if not found then
    select coalesce(max(id), 0) into m from public.notifiche;
    insert into public.notifiche_utente (user_id, letto_fino, mostrato_fino) values (auth.uid(), m, m)
      on conflict (user_id) do nothing;
    select * into s from public.notifiche_utente where user_id = auth.uid() for update;
  end if;
  return s;
end $$;

-- ogni 20 secondi dall'app: avvisi a comparsa da mostrare (una volta sola per utente) e numero di non lette
create or replace function public.notifiche_nuove() returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.notifiche_utente; nuove jsonb; m bigint; nl int;
begin
  if auth.uid() is null then raise exception 'NOTIFICHE: accesso richiesto'; end if;
  s := public._notifiche_stato();
  select coalesce(max(id), 0) into m from public.notifiche;
  select coalesce(jsonb_agg(public._notifica_json(n, s.letto_fino) order by n.id), '[]'::jsonb) into nuove
    from (select * from public.notifiche x where id > s.mostrato_fino and at > now() - interval '2 days' and public._notifica_vede(x)
          order by id limit 20) n;
  update public.notifiche_utente set mostrato_fino = greatest(mostrato_fino, m), updated_at = now() where user_id = auth.uid();
  select count(*) into nl from public.notifiche x where id > s.letto_fino and public._notifica_vede(x);
  return jsonb_build_object('nuove', nuove, 'non_lette', nl, 'ultimo', m);
end $$;

-- campanella e schermata Notifiche: dalla più recente, a pagine (p_prima = id da cui continuare), filtro per gruppo
create or replace function public.notifiche_elenco(p_prima bigint default null, p_n int default 30, p_gruppo text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.notifiche_utente; righe jsonb; nl int;
begin
  if auth.uid() is null then raise exception 'NOTIFICHE: accesso richiesto'; end if;
  s := public._notifiche_stato();
  select coalesce(jsonb_agg(public._notifica_json(n, s.letto_fino) order by n.id desc), '[]'::jsonb) into righe
    from (select * from public.notifiche x
           where (p_prima is null or id < p_prima) and public._notifica_vede(x)
             and (p_gruppo is null or (p_gruppo = 'pagamenti' and tipo in ('pagamento', 'sepa', 'pagamento_ko'))
                  or (p_gruppo = 'documenti' and tipo in ('firmato', 'accettato', 'rifiutato')))
           order by id desc limit greatest(1, least(coalesce(p_n, 30), 100))) n;
  select count(*) into nl from public.notifiche x where id > s.letto_fino and public._notifica_vede(x);
  return jsonb_build_object('righe', righe, 'non_lette', nl, 'letto_fino', s.letto_fino);
end $$;

-- segna come lette fino a p_fino (null = tutte)
create or replace function public.notifiche_lette(p_fino bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.notifiche_utente; m bigint;
begin
  if auth.uid() is null then raise exception 'NOTIFICHE: accesso richiesto'; end if;
  s := public._notifiche_stato();
  select coalesce(max(id), 0) into m from public.notifiche;
  update public.notifiche_utente set letto_fino = greatest(letto_fino, least(coalesce(p_fino, m), m)),
    mostrato_fino = greatest(mostrato_fino, least(coalesce(p_fino, m), m)), updated_at = now() where user_id = auth.uid();
  return public.notifiche_elenco(null, 1, null) - 'righe';
end $$;

-- 4) PERMESSI --------------------------------------------------------------------------------------
revoke all on function public._notifica(text, text, int, bigint, text, text, text), public.notifiche_pagamenti_tr(), public.notifiche_quote_tr(),
  public.notifiche_documenti_tr(), public._notifica_vede(public.notifiche), public._notifica_json(public.notifiche, bigint), public._notifiche_stato(),
  public.notifiche_nuove(), public.notifiche_elenco(bigint, int, text), public.notifiche_lette(bigint) from public, anon, authenticated;
grant execute on function public.notifiche_nuove(), public.notifiche_elenco(bigint, int, text), public.notifiche_lette(bigint) to authenticated;
grant execute on function public._notifica(text, text, int, bigint, text, text, text), public._notifica_vede(public.notifiche),
  public._notifica_json(public.notifiche, bigint), public._notifiche_stato(),
  public.notifiche_nuove(), public.notifiche_elenco(bigint, int, text), public.notifiche_lette(bigint) to service_role;

select 'patch 3h applicata: notifiche (tabelle notifiche e notifiche_utente, trigger su pagamenti, rate e documenti)' as esito;
