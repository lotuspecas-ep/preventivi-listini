-- =====================================================================================================
-- Copia Commissioni · patch 3f · Sibill, fase A: collegamento e lettura (14/12/2026)
-- Idempotente: si può eseguire più volte. Non tocca documenti, impronte, pagamenti né incassi.
-- DA ESEGUIRE SOLO CON OK ESPLICITO DI EDOARDO (Supabase → SQL Editor → incolla → Run).
--
-- Cosa aggiunge
--   sibill_documenti  copia locale delle fatture emesse in Sibill (una riga per documento Sibill), con il
--                     collegamento a cliente e documento del tool. Scrive solo la funzione lp-sibill (service role).
--   sibill_eventi     registro dei webhook ricevuti da Sibill (id evento univoco: i doppioni si scartano).
--   sibill_registra   (solo service role) registra un documento Sibill, trova cliente e documento, crea o
--                     aggiorna la fattura nel tool (fonte 'sibill', sola lettura nell'app).
--   sibill_collega    (amministratori del team) collega a mano una fattura Sibill a un documento del tool.
--
-- Regole
--   · Ambiente 'dev' (account di prova Sibill): solo copia in sibill_documenti, MAI righe in fatture.
--   · Bozze (DRAFT, PENDING_ISSUE): solo copia, nessuna fattura nel tool.
--   · Aggiornamenti più vecchi di quello già registrato (updated_at di Sibill) si ignorano: i webhook
--     possono arrivare in disordine o due volte.
--   · Collegamento automatico, in quest'ordine: fattura già collegata · fattura registrata a mano con lo
--     stesso numero e anno (diventa 'sibill') · numero LP-/PG- del documento citato nelle note o nella
--     causale · unico documento non in bozza del cliente con quella P.IVA. Altrimenti resta "da collegare".
-- =====================================================================================================
begin;

create table if not exists public.sibill_documenti (
  id             text primary key,                      -- id del documento in Sibill
  ambiente       text not null default 'prod',
  tipo           text not null,                         -- INVOICE, CREDIT_NOTE, DEBIT_NOTE, …
  numero         text,
  data           date,
  stato          text not null,                         -- DRAFT, CREATED, SENT, DISCARDED, DELIVERED, NOT_DELIVERED, REFUSED, PENDING_ISSUE
  consegna       text,                                  -- delivery_status di Sibill (testo libero)
  consegnata_il  date,
  formato        text,                                  -- FPR12, FPA12, FSM10
  importo_c      bigint,                                -- gross_amount in centesimi
  iva_c          bigint,
  scadenza       date,                                  -- prima scadenza ancora da pagare
  pagata         boolean,                               -- tutte le scadenze PAID
  controparte    jsonb not null default '{}'::jsonb,    -- {id, nome, piva, cf, sdi, paese}
  note           text,
  cliente_id     text references public.clienti(id) on delete set null,
  doc_id         text references public.documenti(id) on delete set null,
  collegato      text,                                  -- fattura, numero, riferimento, unico, manuale
  fattura_id     uuid references public.fatture(id) on delete set null,
  sibill_upd     timestamptz,
  sync_at        timestamptz not null default now()
);
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'sibill_documenti_ck') then
    alter table public.sibill_documenti add constraint sibill_documenti_ck check (ambiente in ('dev', 'prod')
      and (collegato is null or collegato in ('fattura', 'numero', 'riferimento', 'unico', 'manuale')));
  end if;
end
$ck$;
create index if not exists sibill_documenti_doc_idx on public.sibill_documenti(doc_id);
create index if not exists sibill_documenti_cli_idx on public.sibill_documenti(cliente_id);
create index if not exists sibill_documenti_num_idx on public.sibill_documenti(numero);

alter table public.sibill_documenti enable row level security;
drop policy if exists sibill_documenti_sel on public.sibill_documenti;
create policy sibill_documenti_sel on public.sibill_documenti for select to authenticated using (public.is_team());
revoke all on public.sibill_documenti from anon, authenticated;
grant select on public.sibill_documenti to authenticated;

create table if not exists public.sibill_eventi (
  id          text primary key,                         -- id dell'evento Sibill
  evento      text not null,                            -- document.updated, flow.updated
  oggetto_id  text,
  ricevuto_at timestamptz not null default now(),
  esito       text,
  payload     jsonb
);
create index if not exists sibill_eventi_data_idx on public.sibill_eventi(ricevuto_at);
alter table public.sibill_eventi enable row level security;
drop policy if exists sibill_eventi_sel on public.sibill_eventi;
create policy sibill_eventi_sel on public.sibill_eventi for select to authenticated using (public.is_admin());
revoke all on public.sibill_eventi from anon, authenticated;
grant select on public.sibill_eventi to authenticated;

-- P.IVA o codice fiscale confrontabili: maiuscole, senza spazi né prefisso IT
create or replace function public.sibill_norm_fisc(t text) returns text
language sql immutable set search_path = public as $$
  select nullif(regexp_replace(regexp_replace(upper(coalesce(t, '')), '[^0-9A-Z]', '', 'g'), '^IT(?=[0-9]{11}$)', ''), '')
$$;

-- stato della fattura nel tool dallo stato di Sibill (null = nessuna fattura nel tool)
create or replace function public.sibill_stato_fattura(s text) returns text
language sql immutable set search_path = public as $$
  select case s when 'CREATED' then 'emessa' when 'SENT' then 'inviata' when 'DELIVERED' then 'consegnata'
                when 'NOT_DELIVERED' then 'consegnata' when 'DISCARDED' then 'scartata' when 'REFUSED' then 'scartata'
                else null end
$$;

-- crea o aggiorna la fattura del tool per un documento Sibill già collegato a un documento (uso interno)
create or replace function public.sibill_fattura_tool(p_id text) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  s public.sibill_documenti%rowtype;
  st text;
  fid uuid;
  info jsonb;
begin
  select * into s from public.sibill_documenti where id = p_id;
  if not found or s.doc_id is null or s.ambiente <> 'prod' or s.tipo <> 'INVOICE' then return null; end if;
  st := public.sibill_stato_fattura(s.stato);
  if st is null then return null; end if;
  info := jsonb_build_object('fonte', 'sibill', 'id', s.id, 'stato', s.stato, 'consegna', s.consegna,
            'consegnata_il', s.consegnata_il, 'formato', s.formato, 'pagata', s.pagata, 'collegato', s.collegato);
  -- 1) fattura già legata a questo documento Sibill
  select id into fid from public.fatture where fonte = 'sibill' and esterno_id = s.id;
  -- 2) fattura registrata a mano con lo stesso numero e anno sullo stesso documento: diventa la copia di Sibill
  if fid is null and s.numero is not null then
    select id into fid from public.fatture
     where doc_id = s.doc_id and fonte in ('manuale', 'legacy')
       and upper(trim(coalesce(numero, ''))) = upper(trim(s.numero))
       and (data is null or s.data is null or extract(year from data) = extract(year from s.data))
     order by created_at limit 1;
  end if;
  if fid is null then
    insert into public.fatture(doc_id, numero, data, scadenza, importo_c, stato, inviata_il, descrizione, fonte, esterno_id, sdi)
    values (s.doc_id, s.numero, s.data, s.scadenza, s.importo_c, st,
            case when s.stato in ('SENT', 'DELIVERED', 'NOT_DELIVERED') then coalesce(s.consegnata_il, s.data) end,
            'Fattura emessa con Sibill', 'sibill', s.id, info)
    returning id into fid;
  else
    update public.fatture set doc_id = s.doc_id, numero = s.numero, data = s.data, scadenza = s.scadenza, importo_c = s.importo_c,
           stato = st, inviata_il = coalesce(inviata_il, case when s.stato in ('SENT', 'DELIVERED', 'NOT_DELIVERED') then coalesce(s.consegnata_il, s.data) end),
           fonte = 'sibill', esterno_id = s.id, sdi = info
     where id = fid;
  end if;
  update public.sibill_documenti set fattura_id = fid where id = s.id;
  return fid;
end $$;

-- registra un documento Sibill (chiamata dalla funzione lp-sibill con la service role)
-- p: {id, ambiente, tipo, numero, data, stato, consegna, consegnata_il, formato, importo_c, iva_c, scadenza, pagata,
--     controparte:{id, nome, piva, cf, sdi, paese}, note, testo (note + causale, per cercare LP-/PG-), sibill_upd}
create or replace function public.sibill_registra(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  vid text := nullif(trim(p ->> 'id'), '');
  prev public.sibill_documenti%rowtype;
  esiste boolean;
  upd timestamptz := nullif(p ->> 'sibill_upd', '')::timestamptz;
  v_piva text := public.sibill_norm_fisc(p -> 'controparte' ->> 'piva');
  v_cf text := public.sibill_norm_fisc(p -> 'controparte' ->> 'cf');
  cli text; doc text; come text; n int; rif text; fid uuid;
begin
  if vid is null or nullif(p ->> 'stato', '') is null or nullif(p ->> 'tipo', '') is null then
    raise exception 'Documento Sibill incompleto';
  end if;
  select * into prev from public.sibill_documenti where id = vid;
  esiste := found;
  if esiste and prev.sibill_upd is not null and upd is not null and upd < prev.sibill_upd then
    return jsonb_build_object('ok', true, 'ignorato', 'aggiornamento più vecchio');
  end if;

  -- cliente: P.IVA, poi codice fiscale; solo se l'abbinamento è unico
  if v_piva is not null then
    select count(*), min(c.id) into n, cli from public.clienti c where public.sibill_norm_fisc(c.piva) = v_piva;
    if n <> 1 then cli := null; end if;
  end if;
  if cli is null and v_cf is not null then
    select count(*), min(c.id) into n, cli from public.clienti c where public.sibill_norm_fisc(c.cod_fisc) = v_cf or public.sibill_norm_fisc(c.piva) = v_cf;
    if n <> 1 then cli := null; end if;
  end if;

  -- documento: collegamento già fatto (anche a mano) non si cambia
  if esiste and prev.doc_id is not null then
    doc := prev.doc_id; come := prev.collegato;
  end if;
  if doc is null then
    select f.doc_id into doc from public.fatture f where f.fonte = 'sibill' and f.esterno_id = vid;
    if doc is not null then come := 'fattura'; end if;
  end if;
  if doc is null and nullif(p ->> 'numero', '') is not null then
    select count(distinct f.doc_id), min(f.doc_id) into n, doc from public.fatture f
     where f.fonte in ('manuale', 'legacy') and upper(trim(coalesce(f.numero, ''))) = upper(trim(p ->> 'numero'))
       and (f.data is null or nullif(p ->> 'data', '') is null or extract(year from f.data) = extract(year from (p ->> 'data')::date));
    if n = 1 then come := 'numero'; else doc := null; end if;
  end if;
  if doc is null then
    rif := (regexp_match(upper(coalesce(p ->> 'testo', '') || ' ' || coalesce(p ->> 'note', '')), '\m(LP|PG)-(\d{4})-(\d{3,5})\M'))[1];
    if rif is not null then
      rif := (regexp_match(upper(coalesce(p ->> 'testo', '') || ' ' || coalesce(p ->> 'note', '')), '\m((LP|PG)-\d{4}-\d{3,5})\M'))[1];
      select count(*), min(d.id) into n, doc from public.documenti d where upper(d.numero) = rif and d.status <> 'bozza';
      if n = 1 then come := 'riferimento'; else doc := null; end if;
    end if;
  end if;
  if doc is null and v_piva is not null then
    select count(*), min(d.id) into n, doc from public.documenti d
     where d.tipo in ('ordine', 'pagamento') and d.status <> 'bozza'
       and public.sibill_norm_fisc(d.payload -> 'cli' ->> 'piva') = v_piva;
    if n = 1 then come := 'unico'; else doc := null; end if;
  end if;

  insert into public.sibill_documenti(id, ambiente, tipo, numero, data, stato, consegna, consegnata_il, formato, importo_c, iva_c,
                                      scadenza, pagata, controparte, note, cliente_id, doc_id, collegato, sibill_upd, sync_at)
  values (vid, coalesce(nullif(p ->> 'ambiente', ''), 'prod'), p ->> 'tipo', nullif(p ->> 'numero', ''), nullif(p ->> 'data', '')::date,
          p ->> 'stato', nullif(p ->> 'consegna', ''), nullif(p ->> 'consegnata_il', '')::date, nullif(p ->> 'formato', ''),
          nullif(p ->> 'importo_c', '')::bigint, nullif(p ->> 'iva_c', '')::bigint, nullif(p ->> 'scadenza', '')::date,
          (p ->> 'pagata')::boolean, coalesce(p -> 'controparte', '{}'::jsonb), nullif(p ->> 'note', ''),
          coalesce(cli, prev.cliente_id), doc, come, upd, now())
  on conflict (id) do update set ambiente = excluded.ambiente, tipo = excluded.tipo, numero = excluded.numero, data = excluded.data,
         stato = excluded.stato, consegna = excluded.consegna, consegnata_il = excluded.consegnata_il, formato = excluded.formato,
         importo_c = excluded.importo_c, iva_c = excluded.iva_c, scadenza = excluded.scadenza, pagata = excluded.pagata,
         controparte = excluded.controparte, note = excluded.note, cliente_id = coalesce(excluded.cliente_id, sibill_documenti.cliente_id),
         doc_id = excluded.doc_id, collegato = excluded.collegato, sibill_upd = coalesce(excluded.sibill_upd, sibill_documenti.sibill_upd), sync_at = now();

  fid := public.sibill_fattura_tool(vid);
  return jsonb_build_object('ok', true, 'cliente', coalesce(cli, prev.cliente_id), 'doc', doc, 'collegato', come, 'fattura', fid);
end $$;

-- collegamento a mano: un amministratore del team sceglie il documento del tool
create or replace function public.sibill_collega(p_id text, p_doc text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare fid uuid;
begin
  if not public.is_admin() then raise exception 'Solo gli amministratori del team collegano le fatture di Sibill'; end if;
  if not exists (select 1 from public.sibill_documenti where id = p_id) then raise exception 'Fattura Sibill non trovata'; end if;
  if not exists (select 1 from public.documenti where id = p_doc and status <> 'bozza') then raise exception 'Documento non trovato o ancora in bozza'; end if;
  update public.sibill_documenti set doc_id = p_doc, collegato = 'manuale', sync_at = now() where id = p_id;
  fid := public.sibill_fattura_tool(p_id);
  return jsonb_build_object('ok', true, 'fattura', fid);
end $$;

revoke all on function public.sibill_norm_fisc(text) from public, anon;
revoke all on function public.sibill_stato_fattura(text) from public, anon;
revoke all on function public.sibill_fattura_tool(text) from public, anon, authenticated;
revoke all on function public.sibill_registra(jsonb) from public, anon, authenticated;
revoke all on function public.sibill_collega(text, text) from public, anon;
grant execute on function public.sibill_norm_fisc(text) to authenticated, service_role;
grant execute on function public.sibill_stato_fattura(text) to authenticated, service_role;
grant execute on function public.sibill_fattura_tool(text) to service_role;
grant execute on function public.sibill_registra(jsonb) to service_role;
grant execute on function public.sibill_collega(text, text) to authenticated;

commit;

-- Verifica (tutte true)
select to_regclass('public.sibill_documenti') is not null as tabella_documenti,
       to_regclass('public.sibill_eventi') is not null as tabella_eventi,
       has_function_privilege('authenticated', 'public.sibill_registra(jsonb)', 'execute') = false as registra_solo_service,
       has_function_privilege('authenticated', 'public.sibill_collega(text,text)', 'execute') as collega_per_team;
