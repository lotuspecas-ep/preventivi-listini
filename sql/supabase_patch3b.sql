-- Copia Commissioni · patch 3b (v4.19.0 · Link di pagamento Stripe per ogni rata) · 10/12/2026
--
-- Perché: con il pagamento digitale il link Stripe sapeva incassare solo un pagamento unico oppure
-- primo pagamento + canoni automatici tutti uguali. Le rate scelte a mano (importi o date diverse, es.
-- MA.TI. 738,34 → 4 × 426,34 → 18 × 128,22 → 128,34) non si potevano incassare con Stripe.
-- Decisione di Edoardo (10/12/2026): un link per ogni rata; il cliente paga ogni volta, nessun addebito automatico.
--
-- Cosa aggiunge (niente di esistente viene sostituito):
--   A) tabella public.pagamenti_quote: un link per (documento, rata), con importo, scadenza, stato e sessione
--      Stripe. La vede solo il team; la scrivono solo le funzioni qui sotto e l'Edge Function lp-pagamenti.
--   B) public.pagamento_quota_prepara(...)  dall'app (team): crea o aggiorna il link di una rata.
--      Controlla: modulo Stripe attivo, vendita diretta del team, richiesta PG inviata oppure ordine emesso o
--      firmato, totali coerenti con il documento registrato, rata non ancora coperta dagli incassi.
--      Se esiste un link unico non ancora pagato, lo chiude (stato 'annullato') e restituisce la sessione da
--      far scadere; se il link unico è già avviato o pagato su Stripe, si ferma.
--   C) public.pagamento_quota_incassa(...)  solo per lp-pagamenti (service_role): registra negli incassi del
--      documento il pagamento della rata (metodo 'stripe'), come un pagamento registrato a mano, così Rate,
--      Pagamenti, ricevute e fatture lo vedono senza altre modifiche. Con importo negativo registra un rimborso.
--   D) public.pagamento_quota_link(token, pin)  pagina del cliente dopo la firma (come pagamento_link della 2m):
--      la prima rata ancora da pagare con il suo link, per il pulsante "Paga ora".
--
-- Idempotente: si può rieseguire. Nessun backup necessario (nessuna funzione esistente cambia).
-- Ritorno indietro: sql/supabase_patch3b_indietro.sql (toglie le funzioni; la tabella e i dati restano).

begin;

-- 0) prerequisiti ----------------------------------------------------------------------------------
do $chk$
begin
  if to_regclass('public.pagamenti') is null then raise exception 'Patch 3b: tabella public.pagamenti assente (patch 2m). Niente modificato.'; end if;
  if to_regclass('public.incassi') is null then raise exception 'Patch 3b: tabella public.incassi assente (patch 2n). Niente modificato.'; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'incassi' and column_name = 'estremi') then
    raise exception 'Patch 3b: colonna public.incassi.estremi assente (patch 2s). Niente modificato.'; end if;
  if to_regprocedure('public._doc_event(text, text, text, text, text, jsonb)') is null then raise exception 'Patch 3b: funzione public._doc_event assente (patch 2j). Niente modificato.'; end if;
  if to_regprocedure('public.is_team()') is null then raise exception 'Patch 3b: funzione public.is_team assente. Niente modificato.'; end if;
  if to_regprocedure('public._share_check(text, text)') is null then raise exception 'Patch 3b: funzione public._share_check assente (patch 2m). Niente modificato.'; end if;
end
$chk$;

-- A) link per rata -----------------------------------------------------------------------------------
create table if not exists public.pagamenti_quote (
  doc_id          text not null references public.documenti(id) on delete cascade,
  quota           integer not null,                 -- indice della rata nel piano (0 = prima voce: anticipo, rata 1…)
  token           text not null unique,             -- 48 caratteri esadecimali, come pagamenti.token
  stato           text not null default 'da_pagare',
  voce            text,                             -- es. "Rata 2 di 24"
  scadenza        date,
  importo_c       bigint not null,                  -- da pagare con questo link (IVA inclusa, centesimi)
  coperto_c       bigint not null,                  -- incassi del documento che saldano questa rata (somma delle rate fino a questa)
  totale_c        bigint not null,                  -- totale del documento, IVA inclusa
  incassato_c     bigint not null default 0,
  incassato_il    timestamptz,
  sessione        text,
  sessione_url    text,
  sessione_scade  timestamptz,
  stripe_customer text,
  stripe_pi       text,
  metodo          text,                             -- sepa_debit | card
  eventi          jsonb not null default '[]'::jsonb,
  creato_da       text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  primary key (doc_id, quota)
);
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'pagamenti_quote_ck') then
    alter table public.pagamenti_quote add constraint pagamenti_quote_ck check (
      stato in ('da_pagare','link_aperto','in_elaborazione','pagato','fallito','rimborsato','contestato','annullato')
      and quota between 0 and 199 and importo_c > 0 and coperto_c >= importo_c and totale_c >= coperto_c
      and token ~ '^[0-9a-f]{48}$');
  end if;
end
$ck$;
create index if not exists pagamenti_quote_pi_idx on public.pagamenti_quote(stripe_pi);
create index if not exists pagamenti_quote_stato_idx on public.pagamenti_quote(stato);
alter table public.pagamenti_quote enable row level security;
drop policy if exists pagamenti_quote_team on public.pagamenti_quote;
create policy pagamenti_quote_team on public.pagamenti_quote for select to authenticated using (public.is_team());
-- i privilegi predefiniti di Supabase danno tutto ad anon e authenticated (anche TRUNCATE): si toglie tutto e si dà solo la lettura
revoke all on public.pagamenti_quote from public, anon, authenticated;
grant select on public.pagamenti_quote to authenticated;
grant select, insert, update on public.pagamenti_quote to service_role;

-- B) preparazione del link di una rata (team) -------------------------------------------------------
create or replace function public.pagamento_quota_prepara(p_doc text, p_quota integer, p_voce text, p_scadenza date,
                                                          p_importo_c bigint, p_coperto_c bigint, p_totale_c bigint, p_imp_c bigint)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
-- v4.19 (3b)
declare d public.documenti; imp jsonb; x public.pagamenti; q public.pagamenti_quote; y public.incassi;
        tok text; chiusa text := null; chi text := coalesce(auth.jwt() ->> 'email', '');
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if not public.is_team() then raise exception 'solo il team Lotus Pecas'; end if;
  select valore into imp from public.impostazioni where chiave = 'stripe';
  if not coalesce((imp->>'on')::boolean, false) then raise exception 'modulo Stripe non attivo'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found then raise exception 'documento non trovato'; end if;
  if d.tipo = 'preventivo' then raise exception 'il preventivo non si paga: serve l''ordine o una richiesta di pagamento'; end if;
  if d.tipo = 'pagamento' then
    if d.status <> 'inviato' then raise exception 'richiesta di pagamento non inviata (o annullata)'; end if;
  elsif d.status not in ('emesso','firmato') then raise exception 'documento non emesso'; end if;
  if exists (select 1 from public.utenti_profilo u where u.user_id = d.owner and u.tipo <> 'team') then
    raise exception 'pagamento digitale riservato alla vendita diretta del team';
  end if;
  if p_quota is null or p_quota < 0 or p_quota > 199 then raise exception 'rata non valida'; end if;
  if p_imp_c is null or p_totale_c is null or round(p_imp_c / 100.0) <> coalesce(d.importo, -1) then raise exception 'importi non coerenti con il documento'; end if;
  if p_totale_c <> p_imp_c + round(p_imp_c * 0.22) then raise exception 'totale non coerente'; end if;
  if p_importo_c is null or p_importo_c <= 0 then raise exception 'importo della rata non valido'; end if;
  if p_coperto_c is null or p_coperto_c < p_importo_c or p_coperto_c > p_totale_c then raise exception 'rata non coerente con il piano'; end if;
  if length(coalesce(p_voce, '')) > 80 then raise exception 'descrizione della rata troppo lunga (max 80)'; end if;
  if p_scadenza is not null and (p_scadenza < date '2020-01-01' or p_scadenza > current_date + 3650) then raise exception 'scadenza non valida'; end if;

  select * into y from public.incassi where doc_id = p_doc;
  if coalesce(y.incassato_c, 0) >= p_coperto_c then raise exception 'rata già pagata'; end if;

  -- link unico del documento: se non è avviato si chiude (si passa ai link per rata), altrimenti ci si ferma
  select * into x from public.pagamenti where doc_id = p_doc;
  if found and x.stato <> 'annullato' then
    if x.stato not in ('da_pagare', 'link_aperto', 'fallito') or x.stripe_sub is not null or coalesce(x.incassato_c, 0) > 0 then
      raise exception 'pagamento unico già avviato su Stripe: le rate non si possono pagare con link separati'; end if;
    chiusa := x.sessione;
    update public.pagamenti
       set stato = 'annullato', sessione_url = null, sessione_scade = null, updated_at = now(),
           eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'sostituito_da_link_per_rata', 'da', chi))
                    || coalesce(eventi, '[]'::jsonb), '$[0 to 99]')
     where doc_id = p_doc;
    perform public._doc_event(p_doc, 'pagamento_link_chiuso', 'stripe', '', chi, jsonb_build_object('motivo', 'link per rata'));
  end if;

  select * into q from public.pagamenti_quote where doc_id = p_doc and quota = p_quota;
  if found then
    if q.stato in ('in_elaborazione', 'pagato', 'rimborsato', 'contestato') then raise exception 'rata già avviata su Stripe'; end if;
    if q.stato = 'link_aperto' and (q.importo_c <> p_importo_c or q.coperto_c <> p_coperto_c) then chiusa := coalesce(chiusa, q.sessione); end if;
    update public.pagamenti_quote
       set voce = nullif(trim(coalesce(p_voce, '')), ''), scadenza = p_scadenza, importo_c = p_importo_c, coperto_c = p_coperto_c,
           totale_c = p_totale_c, updated_at = now(),
           stato = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then 'link_aperto' else 'da_pagare' end,
           sessione = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then q.sessione else null end,
           sessione_url = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then q.sessione_url else null end,
           sessione_scade = case when q.stato = 'link_aperto' and q.importo_c = p_importo_c and q.coperto_c = p_coperto_c then q.sessione_scade else null end
     where doc_id = p_doc and quota = p_quota;
    tok := q.token;
  else
    tok := encode(extensions.gen_random_bytes(24), 'hex');
    insert into public.pagamenti_quote(doc_id, quota, token, stato, voce, scadenza, importo_c, coperto_c, totale_c, creato_da)
    values (p_doc, p_quota, tok, 'da_pagare', nullif(trim(coalesce(p_voce, '')), ''), p_scadenza, p_importo_c, p_coperto_c, p_totale_c, chi);
  end if;
  perform public._doc_event(p_doc, 'pagamento_quota_preparato', 'stripe', '', chi,
    jsonb_build_object('quota', p_quota, 'voce', p_voce, 'importo_c', p_importo_c, 'scadenza', p_scadenza, 'tipo', d.tipo, 'stato_doc', d.status));
  return jsonb_build_object('token', tok, 'sessione_da_chiudere', chiusa);
end $function$;

-- C) pagamento (o rimborso) di una rata ricevuto da Stripe: solo lp-pagamenti -----------------------
create or replace function public.pagamento_quota_incassa(p_doc text, p_quota integer, p_importo_c bigint, p_data date,
                                                          p_riferimento text, p_metodo text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
-- v4.19 (3b): chiamata solo dall'Edge Function lp-pagamenti con la chiave di servizio
declare q public.pagamenti_quote; y public.incassi; voce jsonb; nuovo bigint; st text; tot bigint;
begin
  select * into q from public.pagamenti_quote where doc_id = p_doc and quota = p_quota;
  if not found then raise exception 'rata senza link'; end if;
  if p_importo_c is null or p_importo_c = 0 then raise exception 'importo non valido'; end if;
  if p_data is null then p_data := current_date; end if;
  tot := q.totale_c;
  voce := jsonb_build_object('at', now(), 'data', p_data, 'importo_c', p_importo_c, 'metodo', 'stripe',
            'riferimento', nullif(left(trim(coalesce(p_riferimento, '')), 80), ''),
            'note', left(coalesce(q.voce, 'Rata ' || (p_quota + 1)) || case when p_importo_c < 0 then ' · rimborso' else '' end
                    || case p_metodo when 'card' then ' · carta' when 'sepa_debit' then ' · addebito SEPA' else '' end, 300),
            'quota', p_quota, 'da', 'Stripe');
  select * into y from public.incassi where doc_id = p_doc;
  nuovo := greatest(0, least(coalesce(y.incassato_c, 0) + p_importo_c, tot));
  st := case when nuovo >= tot then 'incassato' when nuovo > 0 then 'parziale' else 'da_incassare' end;
  insert into public.incassi (doc_id, stato, incassato_c, incassato_il, estremi)
  values (p_doc, st, nuovo, case when p_importo_c > 0 then p_data end, jsonb_build_array(voce))
  on conflict (doc_id) do update
    set stato = st, incassato_c = nuovo,
        incassato_il = case when p_importo_c > 0 then greatest(coalesce(incassi.incassato_il, p_data), p_data) else incassi.incassato_il end,
        estremi = jsonb_path_query_array(jsonb_build_array(voce) || incassi.estremi, '$[0 to 199]')
  returning * into y;
  perform public._doc_event(p_doc, case when p_importo_c > 0 then 'pagamento_registrato' else 'pagamento_rimborsato' end, 'stripe', '', 'Stripe', voce - 'at' - 'da');
  return to_jsonb(y);
end $function$;

-- D) pagina del cliente: prima rata da pagare (link con PIN, dopo la firma) -----------------------
create or replace function public.pagamento_quota_link(p_token text, p_pin text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $function$
-- v4.19 (3b)
declare r jsonb; q public.pagamenti_quote; inc bigint; n int;
begin
  r := public._share_check(p_token, p_pin);
  if r ? 'error' then return r; end if;
  select coalesce(incassato_c, 0) into inc from public.incassi where doc_id = r->>'id';
  inc := coalesce(inc, 0);
  select count(*) into n from public.pagamenti_quote where doc_id = r->>'id';
  select * into q from public.pagamenti_quote
   where doc_id = r->>'id' and stato in ('da_pagare', 'link_aperto', 'fallito') and coperto_c > inc
   order by quota limit 1;
  if not found then return '{}'::jsonb; end if;
  return jsonb_build_object('token', q.token, 'stato', q.stato, 'importo_c', least(q.importo_c, q.coperto_c - inc),
    'voce', q.voce, 'scadenza', q.scadenza, 'totale_c', q.totale_c, 'link', n);
end $function$;

-- permessi --------------------------------------------------------------------------------------------
revoke all on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) from public, anon;
grant execute on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) to authenticated;
revoke all on function public.pagamento_quota_incassa(text, integer, bigint, date, text, text) from public, anon, authenticated;
grant execute on function public.pagamento_quota_incassa(text, integer, bigint, date, text, text) to service_role;
revoke all on function public.pagamento_quota_link(text, text) from public;
grant execute on function public.pagamento_quota_link(text, text) to anon, authenticated;

commit;

-- Verifica (attese: tutte true)
select
  to_regclass('public.pagamenti_quote') is not null                                                                       as tabella,
  (select relrowsecurity from pg_class where oid = 'public.pagamenti_quote'::regclass)                                     as rls_attiva,
  not has_table_privilege('anon', 'public.pagamenti_quote', 'select')                                                      as chiusa_anon,
  not has_table_privilege('authenticated', 'public.pagamenti_quote', 'insert,update,delete,truncate')                        as utenti_non_scrivono,
  has_function_privilege('authenticated', 'public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)', 'execute') as prepara_team,
  not has_function_privilege('anon', 'public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)', 'execute')    as prepara_chiusa_anon,
  not has_function_privilege('authenticated', 'public.pagamento_quota_incassa(text, integer, bigint, date, text, text)', 'execute')             as incassa_solo_servizio,
  has_function_privilege('service_role', 'public.pagamento_quota_incassa(text, integer, bigint, date, text, text)', 'execute')                  as incassa_servizio,
  has_function_privilege('anon', 'public.pagamento_quota_link(text, text)', 'execute')                                                          as link_cliente;
