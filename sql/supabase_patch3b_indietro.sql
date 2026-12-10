-- Copia Commissioni · ritorno indietro della patch 3b (link di pagamento Stripe per ogni rata) · 10/12/2026
--
-- Toglie le due funzioni della 3b. La tabella public.pagamenti_quote e i suoi dati restano (storico dei link
-- e dei pagamenti; gli incassi già registrati restano negli incassi del documento): senza le funzioni nessuno
-- può creare nuovi link per rata. I link già creati smettono di funzionare quando si ripubblica lp-pagamenti v4.17.
-- Per togliere anche la tabella (solo se è vuota o i dati non servono): drop table public.pagamenti_quote;

begin;
drop function if exists public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint);
drop function if exists public.pagamento_quota_incassa(text, integer, bigint, date, text, text);
drop function if exists public.pagamento_quota_link(text, text);
commit;

select
  to_regprocedure('public.pagamento_quota_prepara(text, integer, text, date, bigint, bigint, bigint, bigint)') is null as prepara_tolta,
  to_regprocedure('public.pagamento_quota_incassa(text, integer, bigint, date, text, text)') is null                  as incassa_tolta,
  to_regprocedure('public.pagamento_quota_link(text, text)') is null                                                  as link_tolta;
