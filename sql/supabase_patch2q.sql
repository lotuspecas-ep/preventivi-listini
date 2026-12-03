-- =====================================================================
-- Copia Commissioni · patch 2q · Fatture (v4.10)
-- richiede la 2n e la 2o · idempotente (si può rieseguire) · nessun dato esistente cancellato
--
-- 1) fatture : una riga per fattura elettronica, più fatture per documento
--              (acconto e saldo, un canone al mese nel noleggio). Oggi registrate a mano,
--              domani anche via API (fonte 'sibill', esterno_id = id della fattura su Sibill).
--              Lo stato del pagamento della fattura NON si salva: l'app lo ricava dagli
--              incassi del documento (Stripe o registrati a mano), in ordine di data.
--              Visibilità e modifica seguono il documento (stesse regole di incassi);
--              le fatture arrivate via API non si modificano né si cancellano dall'app.
-- 2) migrazione: incassi.fattura (v4.8-v4.9, una per documento) → fatture, fonte 'legacy'.
--              Finché qualcuno usa ancora la v4.9 il collegamento resta attivo:
--              ogni fattura salvata dalla v4.9 compare anche qui.
--              incassi.fattura non viene cancellata (si toglierà in una patch successiva).
-- =====================================================================

do $guard$
begin
  if to_regclass('public.incassi') is null then raise exception 'Patch 2q: applicare prima la patch 2n.'; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'incassi' and column_name = 'fattura') then
    raise exception 'Patch 2q: applicare prima la patch 2o.'; end if;
end
$guard$;

-- 1) FATTURE ----------------------------------------------------------------
create table if not exists public.fatture (
  id           uuid primary key default gen_random_uuid(),
  doc_id       text not null references public.documenti(id) on delete cascade,
  numero       text,
  data         date,
  scadenza     date,
  importo_c    bigint,
  stato        text not null default 'emessa',
  inviata_il   date,
  descrizione  text,
  link         text,
  note         text,
  fonte        text not null default 'manuale',
  esterno_id   text,
  sdi          jsonb,
  created_at   timestamptz not null default now(),
  created_by   text,
  updated_at   timestamptz not null default now(),
  updated_by   text
);
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'fatture_ck') then
    alter table public.fatture add constraint fatture_ck check (
          stato in ('emessa', 'inviata', 'consegnata', 'scartata', 'annullata')
      and fonte in ('manuale', 'sibill', 'legacy')
      and (numero is null or length(numero) <= 40)
      and (importo_c is null or importo_c >= 0)
      and (descrizione is null or length(descrizione) <= 200)
      and (note is null or length(note) <= 500)
      and (link is null or (link ~ '^https://' and length(link) <= 500))
      and (sdi is null or octet_length(sdi::text) <= 4000)
      and (stato = 'annullata' or numero is not null)
    );
  end if;
end
$ck$;
create index if not exists fatture_doc_idx on public.fatture(doc_id);
create unique index if not exists fatture_esterno_ux on public.fatture(fonte, esterno_id) where esterno_id is not null;

create or replace function public.fatture_firma() returns trigger
language plpgsql set search_path to 'public' as $function$
begin
  if tg_op = 'INSERT' then new.created_by := coalesce(auth.jwt() ->> 'email', new.created_by); new.created_at := now(); end if;
  new.updated_at := now();
  new.updated_by := coalesce(auth.jwt() ->> 'email', new.updated_by);
  return new;
end $function$;
drop trigger if exists fatture_firma_tg on public.fatture;
create trigger fatture_firma_tg before insert or update on public.fatture
  for each row execute function public.fatture_firma();

alter table public.fatture enable row level security;
-- la visibilità segue quella del documento: la sottoquery su documenti applica le sue policy
drop policy if exists fatture_sel on public.fatture;
create policy fatture_sel on public.fatture for select to authenticated
  using (exists (select 1 from public.documenti d where d.id = fatture.doc_id));
drop policy if exists fatture_ins on public.fatture;
create policy fatture_ins on public.fatture for insert to authenticated
  with check (fonte = 'manuale' and esterno_id is null and exists (select 1 from public.documenti d where d.id = fatture.doc_id));
drop policy if exists fatture_upd on public.fatture;
create policy fatture_upd on public.fatture for update to authenticated
  using (fonte in ('manuale', 'legacy') and exists (select 1 from public.documenti d where d.id = fatture.doc_id))
  with check (fonte in ('manuale', 'legacy') and exists (select 1 from public.documenti d where d.id = fatture.doc_id));
drop policy if exists fatture_del on public.fatture;
create policy fatture_del on public.fatture for delete to authenticated
  using (fonte in ('manuale', 'legacy') and exists (select 1 from public.documenti d where d.id = fatture.doc_id));
revoke all on public.fatture from anon;
grant select, insert, update, delete on public.fatture to authenticated;

-- 2) MIGRAZIONE E COLLEGAMENTO CON LA v4.9 -----------------------------------
-- una fattura v4.9 = riga fonte 'legacy', esterno_id 'inc:<documento>'; 'da emettere' non è una fattura
create or replace function public._fattura_da_incasso(p_doc text, f jsonb) returns void
language plpgsql security definer set search_path to 'public' as $function$
begin
  if f is null or jsonb_typeof(f) <> 'object' or coalesce(f ->> 'stato', '') not in ('emessa', 'inviata', 'consegnata', 'scartata')
     or coalesce(f ->> 'numero', '') = '' then
    delete from public.fatture where fonte = 'legacy' and esterno_id = 'inc:' || p_doc;
    return;
  end if;
  insert into public.fatture as t (doc_id, numero, data, importo_c, stato, inviata_il, link, note, fonte, esterno_id, created_by)
  values (p_doc, left(f ->> 'numero', 40),
          case when (f ->> 'data') ~ '^\d{4}-\d{2}-\d{2}$' then (f ->> 'data')::date end,
          case when jsonb_typeof(f -> 'importo_c') = 'number' and (f ->> 'importo_c')::numeric >= 0 then round((f ->> 'importo_c')::numeric)::bigint end,
          f ->> 'stato',
          case when (f ->> 'inviata_il') ~ '^\d{4}-\d{2}-\d{2}$' then (f ->> 'inviata_il')::date end,
          case when (f ->> 'link') ~ '^https://' and length(f ->> 'link') <= 500 then f ->> 'link' end,
          left(f ->> 'note', 500), 'legacy', 'inc:' || p_doc, f ->> 'agg_da')
  on conflict (fonte, esterno_id) where esterno_id is not null do update set
    numero = excluded.numero, data = excluded.data, importo_c = excluded.importo_c, stato = excluded.stato,
    inviata_il = excluded.inviata_il, link = excluded.link, note = excluded.note;
end $function$;
revoke all on function public._fattura_da_incasso(text, jsonb) from public, anon, authenticated;

create or replace function public.incassi_fattura_sync() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
begin
  if tg_op = 'INSERT' or new.fattura is distinct from old.fattura then
    perform public._fattura_da_incasso(new.doc_id, new.fattura);
  end if;
  return new;
end $function$;
revoke all on function public.incassi_fattura_sync() from public, anon, authenticated;
drop trigger if exists incassi_fattura_sync_tg on public.incassi;
create trigger incassi_fattura_sync_tg after insert or update of fattura on public.incassi
  for each row execute function public.incassi_fattura_sync();

do $mig$
declare r record;
begin
  for r in select doc_id, fattura from public.incassi where fattura is not null loop
    perform public._fattura_da_incasso(r.doc_id, r.fattura);
  end loop;
end
$mig$;

do $fine$
begin
  if to_regclass('public.fatture') is null then raise exception 'Patch 2q: tabella fatture non creata'; end if;
  raise notice 'Patch 2q applicata: fatture (più fatture per documento), migrazione e collegamento con la v4.9.';
end
$fine$;
