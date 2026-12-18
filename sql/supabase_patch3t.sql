-- =====================================================================
-- Copia Commissioni · patch 3t · Link dell'area clienti dopo la firma online (app v4.40.6) · 18/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3t_indietro.sql
--
-- Perché (decisione del 18/12/2026):
--   Finita la firma online, il cliente vede il link della sua area clienti (portale) e può mandarlo al proprio
--   telefono o ai collaboratori. Se la scheda del cliente non ha ancora il portale, il link si crea in quel momento.
--
-- Cosa cambia:
--   1) portale_link_firma(token, PIN): stesso link e stesso PIN della firma, solo per ordini firmati.
--      La scheda è quella che il portale già usa per questo ordine: stessa P.IVA o codice fiscale e stesso ambito
--      (vendite del team → scheda del team; vendite di un partner → scheda di quel partner).
--      Portale attivo → il suo link. Nessun portale → link nuovo, nello storico della scheda («creato dopo la firma online»).
--      Portale disattivato dal team → nessun link: la scelta del team resta.
--      Nessuna scheda con quei dati fiscali → nessun link (l'app non mostra il riquadro).
--   2) lp_db_versione: 3t. Copia di lp_db_versione in backup.funzioni_20261218_3t.
-- Niente cambia per documenti, impronte, PIN, pagamenti e link del portale già esistenti.
-- Si ferma se manca la patch 3s: niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
begin
  if to_regprocedure('public.lp_db_versione()') is null or coalesce(public.lp_db_versione() ->> 'patch', '') < '3s' then
    raise exception 'Patch 3t: serve la patch 3s. Niente modificato.'; end if;
  if to_regclass('public.portale_link') is null or to_regprocedure('public.portale_doc_ids(text, text)') is null
     or to_regprocedure('public.portale_partner_di(text)') is null or to_regprocedure('public._portale_log(text, text, jsonb, text, text, text)') is null then
    raise exception 'Patch 3t: manca il portale cliente (3g). Niente modificato.'; end if;
  if to_regprocedure('public._share_check(text, text)') is null then
    raise exception 'Patch 3t: manca il link con PIN della firma (2j). Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261218_3t (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261218_3t enable row level security;
insert into backup.funzioni_20261218_3t (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid = 'public.lp_db_versione()'::regprocedure
on conflict (nome) do nothing;

-- 1) link dell'area clienti dopo la firma ----------------------------------------------------------------
create or replace function public.portale_link_firma(p_token text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
-- (3t) dopo la firma online: link del portale della scheda del cliente; se manca lo crea, se il team l'ha disattivato no
declare r jsonb; d public.documenti; cid text; rag text; par text; l public.portale_link; tok text; nuovo boolean := false;
begin
  r := public._share_check(p_token, p_pin);
  if r ? 'error' then return r; end if;
  select * into d from public.documenti where id = r ->> 'id';
  if not found or d.tipo <> 'ordine' or d.status <> 'firmato' then return jsonb_build_object('portale', false, 'motivo', 'NON_FIRMATO'); end if;
  -- la scheda: stessi dati fiscali e stesso ambito del portale (l'ordine è tra i suoi documenti); prima quella con il portale attivo
  select c.id, c.ragione into cid, rag
    from public.clienti c left join public.portale_link pl on pl.cliente_id = c.id
   where coalesce(c.active, true)
     and (public.portale_norm_fisc(c.piva) in (public.portale_norm_fisc(d.payload -> 'cli' ->> 'piva'), public.portale_norm_fisc(d.payload -> 'cli' ->> 'codFisc'))
       or public.portale_norm_fisc(c.cod_fisc) in (public.portale_norm_fisc(d.payload -> 'cli' ->> 'codFisc'), public.portale_norm_fisc(d.payload -> 'cli' ->> 'piva')))
     and d.id in (select public.portale_doc_ids(c.id, public.portale_partner_di(c.id)))
   order by (pl.attivo is true) desc, (pl.cliente_id is not null) desc, c.id   -- una scheda disattivata dal team ha la precedenza: niente link
   limit 1;
  if cid is null then return jsonb_build_object('portale', false, 'motivo', 'SCHEDA'); end if;
  select * into l from public.portale_link where cliente_id = cid for update;
  if found and not l.attivo then return jsonb_build_object('portale', false, 'motivo', 'DISATTIVATO'); end if;
  if not found then
    par := public.portale_partner_di(cid);
    tok := encode(extensions.gen_random_bytes(24), 'hex');
    insert into public.portale_link (cliente_id, token, attivo, partner_id, creato_at, creato_da, creato_email, disattivato_at)
    values (cid, tok, true, par, now(), null, 'firma online', null)
    on conflict (cliente_id) do nothing;
    select * into l from public.portale_link where cliente_id = cid;
    if not l.attivo then return jsonb_build_object('portale', false, 'motivo', 'DISATTIVATO'); end if;
    nuovo := (l.token = tok);
    if nuovo then
      perform public._portale_log(cid, 'link_creato_firma', jsonb_build_object('numero', d.numero,
        'ambito', case when par is null then 'team' else 'partner' end), 'cliente', '', '');
    end if;
  end if;
  if not nuovo then perform public._portale_log(cid, 'link_dopo_firma', jsonb_build_object('numero', d.numero), 'cliente', '', ''); end if;
  return jsonb_build_object('portale', true, 'token', l.token, 'nuovo', nuovo, 'cliente', coalesce(rag, ''));
end $$;

-- 2) versione ---------------------------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3t) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3t')
$$;

-- 3) permessi ---------------------------------------------------------------------------------------------
revoke all on function public.portale_link_firma(text, text) from public;
grant execute on function public.portale_link_firma(text, text) to anon, authenticated;
revoke all on function public.lp_db_versione() from public, anon;
grant execute on function public.lp_db_versione() to authenticated;

commit;

-- Verifica (attese: tutte true)
select
  (select (public.lp_db_versione() ->> 'patch')) = '3t'                                                    as versione,
  has_function_privilege('anon', 'public.portale_link_firma(text, text)', 'execute')                       as link_firma_cliente,
  pg_get_functiondef('public.portale_link_firma(text, text)'::regprocedure) like '%(3t)%'                  as funzione_3t,
  (select count(*) from backup.funzioni_20261218_3t) = 1                                                   as copia_1_funzione;
