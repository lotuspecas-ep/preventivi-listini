-- Copia Commissioni · ritorno indietro della patch 2x (v4.15) · 09/12/2026
--
-- Da usare solo subito dopo la patch, prima che si creino, inviino o accettino preventivi nuovi:
-- i preventivi convertiti ancora in bozza tornano ordini con il numero LP di prima; le funzioni tornano
-- quelle salvate in backup.funzioni_20261209_2x; le funzioni, i trigger, i vincoli e le tabelle nuove
-- spariscono. Le colonne nuove restano (vuote, nessun effetto sull'app v4.13.3). Lo storico (doc_events)
-- resta, con l'evento conversione_annullata.
-- Si ferma se esistono preventivi diversi dai 7 convertiti o non più in bozza.

begin;

do $chk$
begin
  if exists (select 1 from public.documenti d where d.tipo = 'preventivo'
              and (d.status <> 'bozza' or not exists (select 1 from backup.conversioni_2x c where c.doc_id = d.id))) then
    raise exception 'Ci sono preventivi nuovi o già inviati: il ritorno indietro automatico non è sicuro';
  end if;
  if exists (select 1 from public.documenti where tipo = 'ordine' and preventivo_id is not null) then
    raise exception 'Ci sono ordini nati da preventivi: il ritorno indietro automatico non è sicuro';
  end if;
end $chk$;

-- 1) i preventivi convertiti tornano ordini (con la guardia della patch: serve il segnale di migrazione)
select set_config('lp.migrazione', '2x', true);
update public.documenti d
   set tipo = 'ordine', numero = c.numero_lp, updated_at = now(),
       payload = jsonb_set(coalesce(d.payload, '{}'::jsonb) #- '{meta,numeroPrecedente}', '{head,numero}', to_jsonb(c.numero_lp), true)
  from backup.conversioni_2x c
 where c.doc_id = d.id and d.tipo = 'preventivo' and d.status = 'bozza';
insert into public.doc_events (doc_id, action, channel, actor, detail)
select c.doc_id, 'conversione_annullata', 'sistema', 'patch 2x indietro', jsonb_build_object('da', c.numero_pv, 'a', c.numero_lp)
  from backup.conversioni_2x c;
create table if not exists backup.conversioni_2x_indietro as select now() as annullata_il, c.* from backup.conversioni_2x c where false;
insert into backup.conversioni_2x_indietro select now(), c.* from backup.conversioni_2x c;
delete from backup.conversioni_2x;

-- 2) job, trigger, indice e vincoli nuovi
select cron.unschedule('lp-preventivi-scadenze') where exists (select 1 from cron.job where jobname = 'lp-preventivi-scadenze');
drop trigger if exists documenti_ins_guard on public.documenti;
drop index if exists public.documenti_numero_uk;
drop index if exists public.documenti_preventivo_idx;
alter table public.documenti drop constraint if exists documenti_stato_ck;
alter table public.documenti drop constraint if exists documenti_tipo_ck;
alter table public.documenti drop constraint if exists documenti_come_ck;

-- 3) funzioni di prima (guard_locked, next_numero, create_share, _conservazione, log_doc_event)
do $fn$
declare r record;
begin
  for r in select definizione from backup.funzioni_20261209_2x loop execute r.definizione; end loop;
end $fn$;

-- 4) funzioni e tabelle nuove
drop function if exists public.prev_apri(text, text, text);
drop function if exists public.prev_cliente_esito(text, text, text, text, text, text, text);
drop function if exists public.prev_esito(text, text, text, text, text, text, text);
drop function if exists public.prev_link_crea(text);
drop function if exists public.prev_link_info(text);
drop function if exists public.prev_link_revoca(text);
drop function if exists public.ordine_annulla(text, text);
drop function if exists public._prev_accetta(text, text, text, text, text, text, jsonb);
drop function if exists public._prev_rifiuta(text, text, text, text, text, text, jsonb);
drop function if exists public._prev_scadenze();
drop function if exists public._prev_scade(text);
drop function if exists public.next_numero_pv();
drop function if exists public._prossimo(text);
drop function if exists public._max_numero(text, int);
drop function if exists public._doc_event_da(text, text, text, text, text, jsonb, text);
drop function if exists public.documenti_ins_guard();
drop function if exists public._oggi();
drop table if exists public.prev_shares;
drop table if exists public.numeratori;

commit;

-- Verifica (attese: tutte true)
select
  (select count(*) from public.documenti where tipo = 'preventivo') = 0                               as nessun_preventivo,
  (select count(*) from public.documenti where status = 'bozza' and numero ~ '^LP-') >= 7               as bozze_lp,
  position('max(' in pg_get_functiondef('public.next_numero()'::regprocedure)) > 0                    as next_numero_di_prima,
  to_regclass('public.prev_shares') is null                                                           as prev_shares_tolta;
