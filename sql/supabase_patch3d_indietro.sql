-- Copia Commissioni · indietro dalla patch 3d: toglie le due funzioni della lingua degli utenti.
-- L'app v4.24.2 continua a funzionare: in Gestisci utente la lingua torna in sola lettura.
-- Le attività "lingua_modificata" già registrate restano.
begin;
drop function if exists public.utente_lingua_salva(uuid, text);
drop function if exists public.utenti_lingue();
commit;
select 'funzioni 3d tolte' as controllo,
  to_regprocedure('public.utenti_lingue()') is null and to_regprocedure('public.utente_lingua_salva(uuid,text)') is null as ok;
