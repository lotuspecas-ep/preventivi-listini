-- Copia Commissioni · patch 2u (v4.13) · 04/12/2026
--
-- 1) clienti.fisc_forzato (jsonb): segno visibile in scheda quando una scheda cliente/partner viene salvata
--    senza codice SDI né PEC (k = 'sdipec') o con SDI ma senza email (k = 'email'), dopo tre tentativi.
--    Forma: {"k": "...", "at": "2026-12-04T15:30:00Z", "da": "email di chi ha forzato"}. Nessun vincolo:
--    la regola la applica l'app; il database conserva il segno (e audit_log, patch 2r, la traccia).
-- 2) conferme_azioni + conferma_recente(): conferma con password per le azioni protette. La scrive solo
--    l'Edge Function lp-accessi (azione "conferma_password", service_role) dopo aver verificato la password
--    di chi chiama; vale 2 minuti per uno scopo preciso (es. "listino_elimina:<id della voce>").
-- 3) Policy restrittiva listino_elimina_conferma su listino_items: una voce si elimina solo se chi elimina
--    ha confermato la password per quella voce negli ultimi 2 minuti. Lettura, modifica, ripristino
--    (insert) e riordino non cambiano. La traccia resta in listino_log (trigger listino_touch).
--
-- Idempotente: si può rieseguire. Nessun dato esistente viene modificato.
-- Prima dell'applicazione: backup.policies_20261204_2u (policy di listino_items e clienti).
-- Ritorno indietro: drop policy listino_elimina_conferma on public.listino_items;
--                   (la colonna e la tabella possono restare: non hanno effetti da sole).

begin;

create schema if not exists backup;
create table if not exists backup.policies_20261204_2u as
  select now() as salvato_il, p.* from pg_policies p
   where p.schemaname = 'public' and p.tablename in ('listino_items', 'clienti');

-- 1) segno di forzatura nella scheda
alter table public.clienti add column if not exists fisc_forzato jsonb;
comment on column public.clienti.fisc_forzato is
  'v4.13: scheda salvata senza SDI né PEC (k=sdipec) o con SDI senza email (k=email) dopo tre tentativi: {k, at, da}';

-- 2) conferme con password
create table if not exists public.conferme_azioni (
  user_id uuid        not null,
  scopo   text        not null check (length(scopo) between 1 and 200),
  at      timestamptz not null default now(),
  primary key (user_id, scopo)
);
alter table public.conferme_azioni enable row level security;    -- nessuna policy permissiva: solo service_role
revoke all on public.conferme_azioni from anon, authenticated;
grant select, insert, update, delete on public.conferme_azioni to service_role;   -- lp-accessi (chiave segreta)
drop policy if exists mfa_aal2 on public.conferme_azioni;          -- come tutte le tabelle public con RLS (patch 2s)
create policy mfa_aal2 on public.conferme_azioni as restrictive for all to authenticated using ((select public.mfa_ok()));

create or replace function public.conferma_recente(p_scopo text, p_sec int default 120) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.conferme_azioni c
                  where c.user_id = auth.uid() and c.scopo = p_scopo
                    and c.at > now() - make_interval(secs => greatest(1, least(p_sec, 600))));
$$;
revoke all on function public.conferma_recente(text, int) from public, anon;
grant execute on function public.conferma_recente(text, int) to authenticated;

-- 3) eliminazione protetta delle voci del listino
drop policy if exists listino_elimina_conferma on public.listino_items;
create policy listino_elimina_conferma on public.listino_items as restrictive for delete to authenticated
  using (public.conferma_recente('listino_elimina:' || id));

commit;

-- Verifiche (tutte true)
select
  exists (select 1 from information_schema.columns
           where table_schema = 'public' and table_name = 'clienti' and column_name = 'fisc_forzato')            as colonna_fisc_forzato,
  (select relrowsecurity from pg_class where oid = 'public.conferme_azioni'::regclass)                          as conferme_rls,
  not has_table_privilege('authenticated', 'public.conferme_azioni', 'select')
    and not has_table_privilege('authenticated', 'public.conferme_azioni', 'insert')                           as conferme_solo_server,
  has_function_privilege('authenticated', 'public.conferma_recente(text,int)', 'execute')
    and not has_function_privilege('anon', 'public.conferma_recente(text,int)', 'execute')                     as conferma_recente_ok,
  exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'listino_items'
             and policyname = 'listino_elimina_conferma' and permissive = 'RESTRICTIVE' and cmd = 'DELETE')     as policy_elimina,
  (select count(*) from pg_policies where policyname = 'mfa_aal2' and schemaname = 'public')
    = (select count(*) from pg_class where relnamespace = 'public'::regnamespace and relkind in ('r', 'p') and relrowsecurity) as mfa_tutte,
  has_table_privilege('service_role', 'public.conferme_azioni', 'insert')                                        as server_scrive,
  (select count(*) from backup.policies_20261204_2u) > 0                                                          as backup_ok;
