-- Copia Commissioni · patch 2y (v4.16 · Anagrafica e Listino) · 09/12/2026
--
-- 1) clienti: tipo di soggetto e forma giuridica, per intestare la fattura (tipi come le controparti di
--    Sibill: COMPANY, CONTRACTOR, PERSON, PA, più l'estero). Colonne nuove, tutte facoltative:
--      soggetto  'societa' | 'individuale' | 'privato' | 'pa' | 'estero'
--      forma     testo leggibile (elenco del Registro delle imprese o scritto a mano)
--      cod_fisc  codice fiscale (persona: 16 caratteri; ente: 11 cifre), separato dalla P.IVA
--      nome, cognome   del titolare (impresa individuale) o del privato
--    I documenti salvano gli stessi dati nel payload (cli.soggetto, cli.forma, cli.codFisc, cli.nome,
--    cli.cognome): se vuoti non entrano nell'impronta, i documenti già emessi restano integri.
-- 2) listino_items.codice: codice / modello della voce (facoltativo). L'app lo porta nel documento;
--    non lo inventa più dall'identificativo interno della voce.
-- 3) listino_gruppi: ordine delle categorie (riga con gruppo '') e dei sottogruppi dentro la categoria.
--    Lettura per il team e per i partner (l'ordine vale anche nel loro listino), scrittura solo
--    amministratori. Traccia in audit_log come le altre tabelle del listino.
-- 4) listino_gruppo_sposta(): sposta un sottogruppo in un'altra categoria o lo rinomina, con le sue %
--    di sconto partner, in una sola transazione (amministratori). I prezzi partner si ricalcolano dai
--    trigger esistenti (listino_calc, listino_sconti_apply).
-- 5) listino_partner(): restituisce anche il codice. Si sostituisce solo se è ancora quella della
--    patch 2k (confronto del testo); altrimenti resta com'è e la verifica lo segnala.
--
-- Idempotente. Nessun impatto su documenti, impronta, numerazione, pagamenti e Edge Functions.
-- Ritorno indietro: in fondo al file (commentato).

begin;

-- 0) backup delle funzioni toccate --------------------------------------------------------------------
create schema if not exists backup;
create table if not exists backup.funzioni_20261209_2y as
  select now() as salvato_il, p.proname as nome, pg_get_function_identity_arguments(p.oid) as argomenti,
         pg_get_functiondef(p.oid) as definizione
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname in ('listino_partner');

-- 1) clienti -----------------------------------------------------------------------------------------
alter table public.clienti add column if not exists soggetto text;
alter table public.clienti add column if not exists forma    text;
alter table public.clienti add column if not exists cod_fisc text;
alter table public.clienti add column if not exists nome     text;
alter table public.clienti add column if not exists cognome  text;
do $ck$
begin
  if not exists (select 1 from pg_constraint where conname = 'clienti_soggetto_ck') then
    alter table public.clienti add constraint clienti_soggetto_ck
      check (soggetto is null or soggetto in ('', 'societa', 'individuale', 'privato', 'pa', 'estero'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'clienti_2y_len_ck') then
    alter table public.clienti add constraint clienti_2y_len_ck
      check (length(coalesce(forma, '')) <= 160 and length(coalesce(cod_fisc, '')) <= 32
         and length(coalesce(nome, '')) <= 120 and length(coalesce(cognome, '')) <= 120);
  end if;
end
$ck$;
comment on column public.clienti.soggetto is 'v4.16: societa | individuale | privato | pa | estero (Sibill: COMPANY, CONTRACTOR, PERSON, PA)';
comment on column public.clienti.forma    is 'v4.16: forma giuridica, testo leggibile';
comment on column public.clienti.cod_fisc is 'v4.16: codice fiscale, separato dalla P.IVA';

-- 2) codice / modello delle voci di listino ----------------------------------------------------------
alter table public.listino_items add column if not exists codice text not null default '';
do $ck2$
begin
  if not exists (select 1 from pg_constraint where conname = 'listino_items_codice_ck') then
    alter table public.listino_items add constraint listino_items_codice_ck check (length(codice) <= 80);
  end if;
end
$ck2$;

-- 3) ordine di categorie e sottogruppi ----------------------------------------------------------------
create table if not exists public.listino_gruppi (
  cat           text not null,
  gruppo        text not null default '',
  ord           integer not null,
  updated_at    timestamptz not null default now(),
  updated_email text default (auth.jwt() ->> 'email'),
  primary key (cat, gruppo)
);
alter table public.listino_gruppi enable row level security;
revoke all on public.listino_gruppi from anon;
grant select, insert, update, delete on public.listino_gruppi to authenticated;
drop policy if exists listino_gruppi_lettura on public.listino_gruppi;
create policy listino_gruppi_lettura on public.listino_gruppi for select to authenticated
  using (public.is_team() or public.mio_livello() is not null);
drop policy if exists listino_gruppi_admin_ins on public.listino_gruppi;
create policy listino_gruppi_admin_ins on public.listino_gruppi for insert to authenticated with check (public.is_admin());
drop policy if exists listino_gruppi_admin_upd on public.listino_gruppi;
create policy listino_gruppi_admin_upd on public.listino_gruppi for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists listino_gruppi_admin_del on public.listino_gruppi;
create policy listino_gruppi_admin_del on public.listino_gruppi for delete to authenticated using (public.is_admin());
do $aud$
begin
  if to_regprocedure('public._audit()') is not null then
    drop trigger if exists audit_tg on public.listino_gruppi;
    create trigger audit_tg after insert or update or delete on public.listino_gruppi
      for each row execute function public._audit('cat', 'gruppo');
  else
    raise notice 'Patch 2y: public._audit() assente, listino_gruppi senza traccia';
  end if;
end
$aud$;

-- 4) sposta o rinomina un sottogruppo -----------------------------------------------------------------
create or replace function public.listino_gruppo_sposta(p_cat text, p_gruppo text, p_cat_nuova text, p_gruppo_nuovo text)
returns integer
language plpgsql security definer set search_path = public as $$
declare
  g_da text := btrim(coalesce(p_gruppo, ''));
  g_a  text := btrim(coalesce(p_gruppo_nuovo, ''));
  o    integer;
  n    integer;
begin
  if not public.is_admin() then raise exception 'Solo gli amministratori del team modificano il listino'; end if;
  if g_da = '' then raise exception 'Indica il sottogruppo da spostare'; end if;
  if g_a = '' or length(g_a) > 80 then raise exception 'Il sottogruppo deve avere un nome (massimo 80 caratteri)'; end if;
  if coalesce(p_cat_nuova, '') = '' or length(p_cat_nuova) > 40 then raise exception 'Categoria non valida'; end if;
  if p_cat = p_cat_nuova and g_da = g_a then return 0; end if;
  if not exists (select 1 from public.listino_items where cat = p_cat and gruppo = g_da) then
    raise exception 'Sottogruppo % non trovato in %', g_da, p_cat;
  end if;
  -- % di sconto del sottogruppo: lo seguono, salvo che la destinazione ne abbia già di sue
  insert into public.listino_sconti (cat, gruppo, livello, pct)
    select p_cat_nuova, g_a, s.livello, s.pct from public.listino_sconti s where s.cat = p_cat and s.gruppo = g_da
  on conflict (cat, gruppo, livello) do nothing;
  delete from public.listino_sconti where cat = p_cat and gruppo = g_da;
  -- posizione: rinomina nella stessa categoria = stesso posto; spostamento = in fondo alla nuova categoria
  select ord into o from public.listino_gruppi where cat = p_cat and gruppo = g_da;
  delete from public.listino_gruppi where cat = p_cat and gruppo = g_da;
  if p_cat <> p_cat_nuova or o is null then
    select coalesce(max(ord), 0) + 10 into o from public.listino_gruppi where cat = p_cat_nuova and gruppo <> '';
  end if;
  insert into public.listino_gruppi (cat, gruppo, ord) values (p_cat_nuova, g_a, o) on conflict (cat, gruppo) do nothing;
  update public.listino_items set cat = p_cat_nuova, gruppo = g_a where cat = p_cat and gruppo = g_da;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.listino_gruppo_sposta(text, text, text, text) from public, anon;
grant execute on function public.listino_gruppo_sposta(text, text, text, text) to authenticated;

-- 5) listino dei partner con il codice (solo se la funzione è ancora quella della patch 2k) -----------
do $lp$
declare
  attesa text := $old$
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
end $old$;
  attuale text;
begin
  select prosrc into attuale from pg_proc where oid = to_regprocedure('public.listino_partner()');
  if attuale is null then raise notice 'Patch 2y: listino_partner() assente, non modificata'; return; end if;
  if position('''codice''' in attuale) > 0 then return; end if;   -- già con il codice
  if regexp_replace(attuale, '\s+', ' ', 'g') <> regexp_replace(attesa, '\s+', ' ', 'g') then
    raise notice 'Patch 2y: listino_partner() diversa da quella della patch 2k, lasciata com''è (codice non incluso per i partner)';
    return;
  end if;
  execute $new$
create or replace function public.listino_partner() returns jsonb
language plpgsql stable security definer set search_path = public as $f$
declare liv text := public.mio_livello();
begin
  if liv is null or liv not in ('standard','pro','premium') then return jsonb_build_object('error','NON_PARTNER'); end if;
  return jsonb_build_object('livello', liv, 'stamp', public.listino_stamp(),
    'items', coalesce((select jsonb_agg(jsonb_build_object(
        'id', i.id, 'cat', i.cat, 'gruppo', i.gruppo, 'nome', i.nome, 'contenuto', i.contenuto, 'specs', i.specs,
        'unita', i.unita, 'model', i.model, 'ord', i.ord, 'prezzo', i.prezzo, 'fee_pct', i.fee_pct, 'active', true,
        'codice', i.codice,
        'std',  case when liv in ('standard','premium') then i.std end,
        'pro',  case when liv in ('pro','premium') then i.pro end,
        'prem', case when liv = 'premium' then i.prem end)
      order by i.cat, i.gruppo, i.ord, i.nome) from public.listino_items i where i.active), '[]'::jsonb));
end $f$;
$new$;
  revoke execute on function public.listino_partner() from public, anon;
  grant execute on function public.listino_partner() to authenticated;
end
$lp$;

commit;

-- Verifica (attese: tutte true)
select
  (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'clienti'
     and column_name in ('soggetto', 'forma', 'cod_fisc', 'nome', 'cognome')) = 5                          as clienti_5_colonne,
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'listino_items'
     and column_name = 'codice')                                                                            as listino_codice,
  (select relrowsecurity from pg_class where oid = 'public.listino_gruppi'::regclass)                       as gruppi_rls,
  not has_table_privilege('anon', 'public.listino_gruppi', 'select')                                        as gruppi_chiusa_anon,
  (select count(*) from pg_policies where schemaname = 'public' and tablename = 'listino_gruppi') = 4       as gruppi_4_policy,
  not has_function_privilege('anon', 'public.listino_gruppo_sposta(text, text, text, text)', 'execute')     as sposta_chiusa_anon,
  position('''codice''' in (select prosrc from pg_proc where oid = to_regprocedure('public.listino_partner()'))) > 0
                                                                                                            as partner_con_codice;

-- Ritorno indietro (solo se serve; le colonne nuove vuote non danno fastidio alla v4.15):
-- begin;
-- drop function if exists public.listino_gruppo_sposta(text, text, text, text);
-- drop table if exists public.listino_gruppi;
-- select definizione from backup.funzioni_20261209_2y where nome = 'listino_partner';  -- da rieseguire
-- alter table public.listino_items drop constraint if exists listino_items_codice_ck, drop column if exists codice;
-- alter table public.clienti drop constraint if exists clienti_soggetto_ck, drop constraint if exists clienti_2y_len_ck,
--   drop column if exists soggetto, drop column if exists forma, drop column if exists cod_fisc,
--   drop column if exists nome, drop column if exists cognome;
-- commit;
