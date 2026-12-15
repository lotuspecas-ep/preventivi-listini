-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3m (app v4.35)
-- Rimette funzioni e policy com'erano dopo la 3l (dalle copie in backup.funzioni_20261215_3m e
-- backup.policies_20261215_3m), toglie il ruolo «Tecnico», il livello Super Admin e le regole «no_tecnico».
-- ATTENZIONE: i tecnici tornano COMMERCIALI e quindi rivedono preventivi, ordini, contratti e pagamenti;
-- il livello Super Admin si perde (tutti gli amministratori tornano a gestire gli utenti del team).
-- Chiedere conferma a Edoardo prima di eseguirlo. Prima rimettere l'app v4.34 e la lp-accessi precedente.
-- =====================================================================
begin;

do $chk$ begin
  if to_regclass('backup.funzioni_20261215_3m') is null or to_regclass('backup.policies_20261215_3m') is null then
    raise exception 'Ritorno 3m: mancano le copie di backup della patch 3m. Niente modificato.'; end if;
end $chk$;

-- 1) funzioni com'erano
do $f$ declare r record; begin
  for r in select def from backup.funzioni_20261215_3m loop execute r.def; end loop;
end $f$;

-- 2) policy com'erano
drop policy if exists impostazioni_lettura on public.impostazioni;
drop policy if exists team_file_read on storage.objects;
drop policy if exists team_file_ins on storage.objects;
drop policy if exists team_file_del on storage.objects;
do $p$ declare r record; begin
  for r in select * from backup.policies_20261215_3m loop
    execute format('create policy %I on %I.%I as %s for %s to %s%s%s', r.policyname, r.schemaname, r.tablename, r.permissive, r.cmd,
      array_to_string(r.roles, ', '),
      case when r.qual is not null then ' using (' || r.qual || ')' else '' end,
      case when r.with_check is not null then ' with check (' || r.with_check || ')' else '' end);
  end loop;
end $p$;
do $nt$ declare r record; begin
  for r in select schemaname, tablename from pg_policies where policyname = 'no_tecnico' and schemaname = 'public' loop
    execute format('drop policy if exists no_tecnico on %I.%I', r.schemaname, r.tablename);
  end loop;
end $nt$;
drop policy if exists no_tecnico_file on storage.objects;

-- 3) profilo: niente tecnici, niente Super Admin
drop trigger if exists utenti_profilo_super_tg on public.utenti_profilo;
drop function if exists public._utenti_profilo_super();
update public.utenti_profilo set ruolo = 'commerciale', updated_at = now(), updated_email = 'ritorno 3m' where tipo = 'team' and ruolo = 'tecnico';
alter table public.utenti_profilo drop constraint if exists utenti_profilo_ruolo_ck;
alter table public.utenti_profilo add constraint utenti_profilo_ruolo_ck check (
  (tipo = 'team' and ruolo in ('admin','commerciale')) or
  (tipo <> 'team' and ruolo in ('titolare','operatore')));
alter table public.utenti_profilo drop constraint if exists utenti_profilo_ruolo_check;
alter table public.utenti_profilo add constraint utenti_profilo_ruolo_check check (ruolo in ('admin','commerciale','titolare','operatore'));
alter table public.utenti_profilo drop column if exists super;

-- 4) funzioni nuove
drop function if exists public.clienti_tecnico();
drop function if exists public.listino_tecnico();
drop function if exists public.super_imposta(uuid, boolean);
drop function if exists public.puo_super(uuid, boolean);
drop function if exists public.puo_eliminare_utente(uuid);
drop function if exists public._utente_elimina(uuid, text);
drop function if exists public.is_super();
drop function if exists public.is_tecnico();
drop function if exists public.is_staff();

commit;

select 'ritorno 3m eseguito: ' ||
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
     and p.proname in ('is_team','_team_solo','_notifica_vede','puo_assegnare','puo_gestire_utente','mio_profilo','utenti_lista') and p.prosrc like '%(3m)%') || ' funzioni 3m rimaste (atteso 0), ' ||
  (select count(*) from pg_policies where policyname in ('no_tecnico','no_tecnico_file')) || ' regole no_tecnico rimaste (atteso 0), ' ||
  (select count(*) from public.utenti_profilo where ruolo = 'tecnico') || ' tecnici rimasti (atteso 0)' as esito;
