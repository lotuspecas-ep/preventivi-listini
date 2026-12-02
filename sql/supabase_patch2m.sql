-- =====================================================================
-- Copia Commissioni · patch 2m · Modulo "Pagamenti digitali (Stripe)"
-- v4.4 · richiede la 2l · idempotente (si può rieseguire)
--
-- Cosa aggiunge (nessuna tabella esistente viene modificata):
--   1) impostazioni            : impostazioni dell'app (modulo Stripe on/off, metodi, soglia carta)
--   2) pagamenti               : un pagamento Stripe per documento (piano, stato, riferimenti Stripe)
--   3) pagamento_prepara(...)  : il team prepara il pagamento di un documento emesso (genera il token del link)
--   4) pagamento_link(...)     : il cliente, con link + PIN, legge il link di pagamento prima di firmare
--
-- Le chiavi Stripe NON stanno nel database: sono segreti della Edge Function lp-pagamenti
-- (STRIPE_SECRET_KEY, STRIPE_WEBHOOK_SECRET). Gli stati dei pagamenti li scrive solo la
-- Edge Function (service role); dall'app il team li legge.
-- =====================================================================

-- 0) GUARDIA ------------------------------------------------------------
do $guard$
begin
  if to_regprocedure('public.is_admin()') is null or to_regprocedure('public.is_team()') is null
     or to_regclass('public.utenti_profilo') is null then
    raise exception 'Patch 2m: applicare prima la patch 2l (ruoli e utenti_profilo).';
  end if;
  if to_regprocedure('public._share_check(text,text)') is null or to_regprocedure('public._doc_event(text,text,text,text,text,jsonb)') is null then
    raise exception 'Patch 2m: mancano le funzioni del link cliente (patch 2j).';
  end if;
end
$guard$;

-- 1) IMPOSTAZIONI ---------------------------------------------------------
create table if not exists public.impostazioni (
  chiave     text primary key,
  valore     jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  updated_by text
);
alter table public.impostazioni enable row level security;
drop policy if exists impostazioni_lettura on public.impostazioni;
create policy impostazioni_lettura on public.impostazioni for select to authenticated using (true);
drop policy if exists impostazioni_admin_ins on public.impostazioni;
create policy impostazioni_admin_ins on public.impostazioni for insert to authenticated with check (public.is_admin());
drop policy if exists impostazioni_admin_upd on public.impostazioni;
create policy impostazioni_admin_upd on public.impostazioni for update to authenticated using (public.is_admin()) with check (public.is_admin());
revoke all on public.impostazioni from anon;
grant select, insert, update on public.impostazioni to authenticated;

-- modulo spento di default
insert into public.impostazioni(chiave, valore)
values ('stripe', '{"on":false,"sepa":true,"carta":true,"carta_max":2000}'::jsonb)
on conflict (chiave) do nothing;

-- 2) PAGAMENTI ------------------------------------------------------------
create table if not exists public.pagamenti (
  doc_id          text primary key references public.documenti(id) on delete cascade,
  token           text not null unique,
  stato           text not null default 'da_pagare',
  piano           jsonb not null,          -- {impC, totaleC, unaTantumC, primoC, ricorrenti:[{nome, importoC, intervallo, periodi}]}
  importo_c       bigint not null,         -- totale del documento, IVA inclusa, in centesimi
  incassato_c     bigint not null default 0,
  sessione        text,
  sessione_url    text,
  sessione_scade  timestamptz,
  stripe_customer text,
  stripe_pi       text,
  stripe_sub      text,
  metodo          text,                    -- sepa_debit | card
  abbonamento     jsonb,                   -- {stato, periodi, pagati, fine}
  eventi          jsonb not null default '[]'::jsonb,
  creato_da       text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'pagamenti_stato_ck') then
    alter table public.pagamenti add constraint pagamenti_stato_ck check (stato in
      ('da_pagare','link_aperto','in_elaborazione','pagato','fallito','rimborsato','contestato','annullato'));
  end if;
end
$ck$;
create index if not exists pagamenti_stato_idx on public.pagamenti(stato);
alter table public.pagamenti enable row level security;
drop policy if exists pagamenti_team on public.pagamenti;
create policy pagamenti_team on public.pagamenti for select to authenticated using (public.is_team());
revoke all on public.pagamenti from anon;
revoke insert, update, delete on public.pagamenti from authenticated;
grant select on public.pagamenti to authenticated;

-- 3) PREPARAZIONE (team, documento emesso, metodo "stripe") ----------------
create or replace function public.pagamento_prepara(p_doc text, p_piano jsonb)
returns text language plpgsql security definer set search_path to 'public','extensions' as $function$
declare d public.documenti; imp jsonb; x public.pagamenti; tok text;
        v_imp bigint; v_tot bigint; v_una bigint; v_somma bigint; r jsonb; n int := 0; intv text := null; per int := null;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'solo il team Lotus Pecas'; end if;
  select valore into imp from public.impostazioni where chiave = 'stripe';
  if not coalesce((imp->>'on')::boolean, false) then raise exception 'modulo Stripe non attivo'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found then raise exception 'documento non trovato'; end if;
  if coalesce(d.payload->'pay'->>'method','') <> 'stripe' then raise exception 'il documento non prevede il pagamento digitale'; end if;
  if coalesce(d.payload->'pay'->>'mode','classica') <> 'classica' then raise exception 'pagamento digitale non disponibile per il noleggio'; end if;
  if d.status not in ('emesso','firmato') then raise exception 'documento non emesso'; end if;
  if exists (select 1 from public.utenti_profilo u where u.user_id = d.owner and u.tipo <> 'team') then
    raise exception 'pagamento digitale riservato alla vendita diretta del team';
  end if;
  -- coerenza del piano con il documento registrato
  v_imp := (p_piano->>'impC')::bigint;
  v_tot := (p_piano->>'totaleC')::bigint;
  v_una := (p_piano->>'unaTantumC')::bigint;
  if v_imp is null or v_tot is null or v_una is null or v_una < 0 then raise exception 'piano non valido'; end if;
  if round(v_imp / 100.0) <> coalesce(d.importo, -1) then raise exception 'piano non coerente con il documento'; end if;
  if v_tot <> v_imp + round(v_imp * 0.22) then raise exception 'totale del piano non coerente'; end if;
  v_somma := v_una;
  for r in select * from jsonb_array_elements(coalesce(p_piano->'ricorrenti','[]'::jsonb)) loop
    n := n + 1;
    if (r->>'importoC')::bigint <= 0 or (r->>'periodi')::int < 2 or (r->>'intervallo') not in ('month','year') then
      raise exception 'canone non valido'; end if;
    if intv is not null and (intv <> r->>'intervallo' or per <> (r->>'periodi')::int) then
      raise exception 'i canoni devono avere stessa cadenza e durata'; end if;
    intv := r->>'intervallo'; per := (r->>'periodi')::int;
    v_somma := v_somma + (r->>'importoC')::bigint * (r->>'periodi')::int;
  end loop;
  if v_somma <> v_tot then raise exception 'il piano non copre il totale del documento'; end if;

  select * into x from public.pagamenti where doc_id = p_doc;
  if found and x.stato in ('in_elaborazione','pagato','rimborsato','contestato') then
    raise exception 'pagamento già avviato: non si può modificare';
  end if;
  tok := coalesce(x.token, encode(extensions.gen_random_bytes(24), 'hex'));
  insert into public.pagamenti(doc_id, token, stato, piano, importo_c, creato_da)
  values (p_doc, tok, 'da_pagare', p_piano, v_tot, coalesce(auth.jwt() ->> 'email',''))
  on conflict (doc_id) do update set piano = excluded.piano, importo_c = excluded.importo_c,
    stato = 'da_pagare', sessione = null, sessione_url = null, sessione_scade = null, updated_at = now();
  perform public._doc_event(p_doc, 'pagamento_preparato', 'stripe', '', coalesce(auth.jwt() ->> 'email',''),
    jsonb_build_object('totale_c', v_tot, 'canoni', n));
  return tok;
end $function$;
revoke execute on function public.pagamento_prepara(text, jsonb) from public, anon;
grant execute on function public.pagamento_prepara(text, jsonb) to authenticated;

-- 4) LINK DI PAGAMENTO PER IL CLIENTE (stesso controllo link + PIN della firma) --
create or replace function public.pagamento_link(p_token text, p_pin text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
declare r jsonb; x public.pagamenti;
begin
  r := public._share_check(p_token, p_pin);
  if r ? 'error' then return r; end if;
  select * into x from public.pagamenti where doc_id = r->>'id';
  if not found then return '{}'::jsonb; end if;
  return jsonb_build_object('token', x.token, 'stato', x.stato, 'primo_c', (x.piano->>'primoC')::bigint,
    'totale_c', x.importo_c, 'ricorrenti', coalesce(x.piano->'ricorrenti','[]'::jsonb));
end $function$;
revoke execute on function public.pagamento_link(text, text) from public;
grant execute on function public.pagamento_link(text, text) to anon, authenticated;

-- 5) CONTROLLI ------------------------------------------------------------
do $chk$
begin
  if to_regclass('public.impostazioni') is null or to_regclass('public.pagamenti') is null then
    raise exception 'Patch 2m: tabelle non create'; end if;
  if not exists (select 1 from public.impostazioni where chiave = 'stripe') then
    raise exception 'Patch 2m: impostazione stripe mancante'; end if;
  raise notice 'Patch 2m applicata: impostazioni, pagamenti, pagamento_prepara, pagamento_link.';
end
$chk$;
