-- Copia Commissioni · ritorno dalla patch 3e: rimette pagamento_prepara, pagamento_quota_prepara, pagamento_link e pagamento_registra
-- come erano prima (copia in backup.funzioni_20261214_3e). I link già preparati con il piano 'abbonamento' restano
-- nella tabella: con lp-pagamenti v4.26 continuano a funzionare; tornando anche a lp-pagamenti v4.25 andrebbero
-- ricreati (link per rata) da Incassi e fatturazione → Rate.
begin;
do $$ declare r record; n int := 0; begin
  if to_regclass('backup.funzioni_20261214_3e') is null then raise exception 'Copia della patch 3e assente: niente da rimettere.'; end if;
  for r in select proname, def from backup.funzioni_20261214_3e loop execute r.def; n := n + 1; end loop;
  if n <> 4 then raise exception 'Copia della patch 3e incompleta (% funzioni su 4).', n; end if;
end $$;
revoke execute on function public.pagamento_prepara(text, jsonb) from public, anon;
grant execute on function public.pagamento_prepara(text, jsonb) to authenticated;
revoke all on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) from public, anon;
grant execute on function public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint) to authenticated;
revoke execute on function public.pagamento_link(text, text) from public;
grant execute on function public.pagamento_link(text, text) to anon, authenticated;
revoke all on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) from public, anon;
grant execute on function public.pagamento_registra(text, date, bigint, text, text, text, bigint) to authenticated;
commit;
select pg_get_functiondef('public.pagamento_prepara(text, jsonb)'::regprocedure) not like '%v4.26 (3e)%' as prepara_come_prima;
