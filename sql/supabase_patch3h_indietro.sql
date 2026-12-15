-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3h (notifiche)
-- Toglie trigger, funzioni e tabelle delle notifiche (lo storico delle notifiche viene cancellato).
-- Pagamenti, rate e documenti non cambiano. L'app torna da sola agli avvisi calcolati nel browser (v4.22).
-- =====================================================================
drop trigger if exists notifiche_pagamenti on public.pagamenti;
do $$ begin
  if to_regclass('public.pagamenti_quote') is not null then execute 'drop trigger if exists notifiche_quote on public.pagamenti_quote'; end if;
end $$;
drop trigger if exists notifiche_documenti on public.documenti;
drop function if exists public.notifiche_lette(bigint);
drop function if exists public.notifiche_elenco(bigint, int, text);
drop function if exists public.notifiche_nuove();
drop function if exists public._notifiche_stato();
drop function if exists public._notifica_json(public.notifiche, bigint);
drop function if exists public._notifica_vede(public.notifiche);
drop function if exists public.notifiche_documenti_tr();
drop function if exists public.notifiche_quote_tr();
drop function if exists public.notifiche_pagamenti_tr();
drop function if exists public._notifica(text, text, int, bigint, text, text, text);
drop table if exists public.notifiche_utente;
drop table if exists public.notifiche;
select 'patch 3h tolta' as esito;
