-- Copia Commissioni · patch 3f INDIETRO · toglie la fase A di Sibill (14/12/2026)
-- Le fatture create da Sibill nel tool (fonte 'sibill') restano: per toglierle servirebbe una scelta esplicita.
begin;
drop function if exists public.sibill_collega(text, text);
drop function if exists public.sibill_registra(jsonb);
drop function if exists public.sibill_fattura_tool(text);
drop function if exists public.sibill_stato_fattura(text);
drop function if exists public.sibill_norm_fisc(text);
drop table if exists public.sibill_eventi;
drop table if exists public.sibill_documenti;
commit;
select to_regclass('public.sibill_documenti') is null as tolta_documenti, to_regclass('public.sibill_eventi') is null as tolta_eventi;
