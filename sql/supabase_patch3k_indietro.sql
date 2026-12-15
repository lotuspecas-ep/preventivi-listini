-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3k (Report e Gestionale del team)
-- ATTENZIONE: cancella report, note, segnalazioni, calendario, chiusure ed elenco dei dipendenti.
-- Prima di eseguirlo scarica dal Gestionale il file delle buste paga dei mesi che servono.
-- I file già caricati restano nel bucket "team": si tolgono da Supabase → Storage → team (il database non
-- permette di cancellarli da qui). L'app torna da sola a nascondere le due sezioni della Home.
-- =====================================================================
drop policy if exists team_file_read on storage.objects;
drop policy if exists team_file_ins on storage.objects;
drop policy if exists team_file_del on storage.objects;
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and (p.proname like 'team\_%' or p.proname like '\_team\_%') loop
    execute 'drop function if exists ' || f || ' cascade';
  end loop;
end $$;
drop table if exists public.team_note;
drop table if exists public.team_report;
drop table if exists public.team_utente;
drop table if exists public.team_chiusure;
drop table if exists public.team_voci;
drop table if exists public.team_dipendenti;
select 'patch 3k tolta (i file restano nel bucket "team")' as esito;
