-- Copia Commissioni · ritorno indietro della patch 3a (v4.18.0) · 10/12/2026
-- Rimette incasso_sollecito della patch 2p e pagamento_registra della 2s (salvate in backup.funzioni_20261210_3a).
-- I messaggi già registrati restano nella cronologia; quelli con scopo avviso o ricevuta e il
-- riferimento alla rata restano leggibili dall'app ma non se ne possono registrare di nuovi.
begin;
do $ind$
declare r record;
begin
  if to_regclass('backup.funzioni_20261210_3a') is null then raise exception '3a indietro: backup assente, niente da ripristinare'; end if;
  drop function if exists public.incasso_sollecito(text, text, text, text, integer, text);
  for r in select definizione from backup.funzioni_20261210_3a loop execute r.definizione; end loop;
end
$ind$;
revoke all on function public.incasso_sollecito(text, text, text, text) from public, anon;
grant execute on function public.incasso_sollecito(text, text, text, text) to authenticated;
revoke all on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) from public, anon;
grant execute on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) to authenticated;
commit;

-- Verifica (attese: tutte true)
select
  to_regprocedure('public.incasso_sollecito(text, text, text, text)') is not null                    as funzione_2p,
  to_regprocedure('public.incasso_sollecito(text, text, text, text, integer, text)') is null         as senza_3a,
  (select md5(prosrc) from pg_proc where proname = 'incasso_sollecito') = '84eb9d8220e1568538991b2b164f0b68' as uguale_alla_2p,
  (select md5(prosrc) from pg_proc where proname = 'pagamento_registra') = '5e2e734ec4c1183038a24963f137df5f' as registra_uguale_alla_2s;
