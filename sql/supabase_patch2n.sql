-- =====================================================================
-- Copia Commissioni · patch 2n · Sezione "Pagamenti" (v4.5)
-- richiede la 2m · idempotente (si può rieseguire) · nessuna tabella esistente modificata
--
-- 1) incassi                 : per documento firmato, con qualunque metodo: scadenza, stato
--                              manuale (bonifico, Ri.Ba., SDD), importo incassato, solleciti.
--                              Chi vede il documento (RLS di documenti) vede e aggiorna il suo incasso:
--                              il team tutto, ogni partner i propri (il Premium anche la sua rete).
-- 2) incasso_sollecito(...)   : registra un promemoria inviato (WhatsApp o email) senza sovrascrivere
-- 3) pagamento_prepara(...)   : il link Stripe si crea anche dopo la firma e con un metodo diverso
--                              da "Pagamento digitale". Restano: solo team, vendita diretta, no noleggio.
-- L'impronta dei documenti non cambia: incassi e pagamenti stanno fuori da documenti.payload.
-- =====================================================================

-- 0) GUARDIA ------------------------------------------------------------
do $guard$
begin
  if to_regclass('public.pagamenti') is null or to_regclass('public.impostazioni') is null
     or to_regprocedure('public.pagamento_prepara(text,jsonb)') is null then
    raise exception 'Patch 2n: applicare prima la patch 2m (pagamenti digitali).';
  end if;
  if to_regprocedure('public.is_team()') is null or to_regprocedure('public._doc_event(text,text,text,text,text,jsonb)') is null then
    raise exception 'Patch 2n: mancano is_team / _doc_event (patch 2j-2l).';
  end if;
end
$guard$;

-- 1) INCASSI --------------------------------------------------------------
create table if not exists public.incassi (
  doc_id        text primary key references public.documenti(id) on delete cascade,
  scadenza      date,
  stato         text not null default 'da_incassare',
  incassato_c   bigint not null default 0,
  incassato_il  date,
  note          text,
  solleciti     jsonb not null default '[]'::jsonb,   -- [{at, canale, a, da}] più recente in testa
  updated_at    timestamptz not null default now(),
  updated_by    text
);
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'incassi_stato_ck') then
    alter table public.incassi add constraint incassi_stato_ck
      check (stato in ('da_incassare','parziale','incassato','insoluto'));
  end if;
end
$ck$;
create index if not exists incassi_scadenza_idx on public.incassi(scadenza);

create or replace function public.incassi_firma() returns trigger
language plpgsql set search_path to 'public' as $function$
begin
  new.updated_at := now();
  new.updated_by := coalesce(auth.jwt() ->> 'email', new.updated_by);
  return new;
end $function$;
drop trigger if exists incassi_firma_tg on public.incassi;
create trigger incassi_firma_tg before insert or update on public.incassi
  for each row execute function public.incassi_firma();

alter table public.incassi enable row level security;
-- la visibilità segue quella del documento: la sottoquery su documenti applica le sue policy
drop policy if exists incassi_sel on public.incassi;
create policy incassi_sel on public.incassi for select to authenticated
  using (exists (select 1 from public.documenti d where d.id = incassi.doc_id));
drop policy if exists incassi_ins on public.incassi;
create policy incassi_ins on public.incassi for insert to authenticated
  with check (exists (select 1 from public.documenti d where d.id = incassi.doc_id));
drop policy if exists incassi_upd on public.incassi;
create policy incassi_upd on public.incassi for update to authenticated
  using (exists (select 1 from public.documenti d where d.id = incassi.doc_id))
  with check (exists (select 1 from public.documenti d where d.id = incassi.doc_id));
revoke all on public.incassi from anon;
revoke delete on public.incassi from authenticated;
grant select, insert, update on public.incassi to authenticated;

-- 2) SOLLECITO (append atomico, con i permessi di chi lo invia) ----------------
create or replace function public.incasso_sollecito(p_doc text, p_canale text, p_a text)
returns jsonb language plpgsql security invoker set search_path to 'public' as $function$
declare s jsonb; r public.incassi;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if p_canale not in ('whatsapp','email') then raise exception 'canale non valido'; end if;
  s := jsonb_build_object('at', now(), 'canale', p_canale, 'a', left(coalesce(p_a,''), 120),
                          'da', coalesce(auth.jwt() ->> 'email',''));
  insert into public.incassi(doc_id, solleciti) values (p_doc, jsonb_build_array(s))
  on conflict (doc_id) do update set solleciti = jsonb_path_query_array(jsonb_build_array(s) || incassi.solleciti, '$[0 to 49]')
  returning * into r;
  if r.doc_id is null then raise exception 'documento non accessibile'; end if;
  return to_jsonb(r);
end $function$;
revoke execute on function public.incasso_sollecito(text, text, text) from public, anon;
grant execute on function public.incasso_sollecito(text, text, text) to authenticated;

-- 3) PREPARAZIONE DEL LINK STRIPE: anche dopo la firma, con qualsiasi metodo --------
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
  -- v4.5: nessun vincolo sul metodo scelto nell'offerta (link creabile anche dopo la firma)
  if coalesce(d.payload->'pay'->>'mode','classica') <> 'classica' then raise exception 'pagamento digitale non disponibile per il noleggio'; end if;
  if d.status not in ('emesso','firmato') then raise exception 'documento non emesso'; end if;
  if exists (select 1 from public.utenti_profilo u where u.user_id = d.owner and u.tipo <> 'team') then
    raise exception 'pagamento digitale riservato alla vendita diretta del team';
  end if;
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
    jsonb_build_object('totale_c', v_tot, 'canoni', n, 'metodo_offerta', coalesce(d.payload->'pay'->>'method',''), 'stato_doc', d.status));
  return tok;
end $function$;
revoke execute on function public.pagamento_prepara(text, jsonb) from public, anon;
grant execute on function public.pagamento_prepara(text, jsonb) to authenticated;

-- 4) CONTROLLI ------------------------------------------------------------
do $chk$
begin
  if to_regclass('public.incassi') is null then raise exception 'Patch 2n: tabella incassi non creata'; end if;
  if to_regprocedure('public.incasso_sollecito(text,text,text)') is null then raise exception 'Patch 2n: incasso_sollecito mancante'; end if;
  raise notice 'Patch 2n applicata: incassi, incasso_sollecito, pagamento_prepara senza vincolo sul metodo.';
end
$chk$;
