-- =====================================================================
-- Copia Commissioni · patch 3o · Report e Note: stati, più tag, testo formattato, link con anteprima, allegati,
-- commenti e risposte; richieste su giorni sparsi (app v4.37) · 16/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3o_indietro.sql
--
-- Perché (richieste di Edoardo del 16/12/2026):
--   - attività del report con più tag, uno stato (Fatto · Operativo · In attesa · Concluso), testo formattato
--     (grassetto, corsivo, sottolineato, elenchi), link con anteprima e allegati;
--   - commenti alle attività e risposte alle note e alle segnalazioni, con tag, link e allegati: li leggono e scrivono
--     l'autore, gli amministratori e i colleghi taggati (decisione del 16/12); chi viene taggato in un commento entra
--     nella conversazione;
--   - richiesta di assenza su giorni non consecutivi: una voce per tratto, legate da un gruppo, decise in blocco.
--
-- Cosa cambia:
--   1) _team_cap: campi nuovi delle attività (ks tag, s stato, xh testo formattato ripulito, l link con anteprima,
--      f allegati, o origine del riporto). Una scheda rimasta alla v4.36 (v < 3) non li cancella: restano quelli salvati.
--   2) team_report_salva: limite del contenuto più alto (testo formattato), menzioni con tag, stato, testo, link e file.
--   3) team_note.testo_h (testo formattato), _team_nota_json, team_nota_salva, team_menzioni_imposta.
--   4) tabella team_commenti (nessun accesso diretto) e funzioni team_commenti, team_commento_salva, team_commento_elimina;
--      avviso «commento» a chi partecipa; menzioni anche nei commenti (ambito «commento»).
--   5) team_menzioni: restituisce anche il riferimento (per aprire la conversazione) e i commenti.
--   6) _notifica_vede: l'avviso «commento» lo vede solo il destinatario.
--   7) file del bucket «team»: li legge anche chi vede l'elemento a cui sono allegati (taggati, conversazione);
--      le immagini delle anteprime (cartella anteprime/, scritte dalla funzione lp-anteprima) tutto lo staff.
--   8) team_voci.gruppo, _team_voce_json, team_voce_salva; team_gruppo_decidi (solo amministratori).
--   Copia delle funzioni sostituite in backup.funzioni_20261216_3o.
-- Niente cambia per report, note e richieste già salvati.
-- Si ferma se mancano le patch 3k, 3l o 3m: niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
begin
  if to_regprocedure('public._team_cap(jsonb)') is null or to_regclass('public.menzioni') is null then raise exception 'Patch 3o: serve la patch 3l. Niente modificato.'; end if;
  if to_regprocedure('public.is_staff()') is null then raise exception 'Patch 3o: serve la patch 3m (is_staff). Niente modificato.'; end if;
  if to_regclass('public.team_note') is null or to_regclass('public.team_voci') is null then raise exception 'Patch 3o: serve la patch 3k. Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261216_3o (nome text primary key, definizione text not null, at timestamptz not null default now());
insert into backup.funzioni_20261216_3o (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid in ('public._team_cap(jsonb)'::regprocedure, 'public.team_report_salva(jsonb)'::regprocedure,
                 'public._team_nota_json(public.team_note)'::regprocedure, 'public.team_nota_salva(jsonb)'::regprocedure,
                 'public.team_menzioni_imposta(text, text, uuid[])'::regprocedure, 'public.team_menzioni(integer)'::regprocedure,
                 'public._notifica_vede(public.notifiche)'::regprocedure, 'public._team_voce_json(public.team_voci, boolean, boolean)'::regprocedure,
                 'public.team_voce_salva(jsonb)'::regprocedure)
on conflict (nome) do nothing;

-- 1) colonne e vincoli ------------------------------------------------------------------------------------
alter table public.team_note add column if not exists testo_h text not null default '';
alter table public.team_voci add column if not exists gruppo uuid;
create index if not exists team_voci_gruppo on public.team_voci (gruppo) where gruppo is not null;
alter table public.menzioni drop constraint if exists menzioni_ambito_check;
alter table public.menzioni add constraint menzioni_ambito_check check (ambito in ('report','nota','segnalazione','voce','commento'));

-- 2) testo formattato: restano solo grassetto, corsivo, sottolineato, elenchi e a capo, senza attributi -------------
create or replace function public._team_html(p text) returns text
language plpgsql immutable set search_path = public as $$
declare s text := left(coalesce(p, ''), 60000);
begin
  s := regexp_replace(s, '<(script|style|iframe|object|embed|template|svg|math)\M.*?</\1\s*>', '', 'gi');
  s := regexp_replace(s, '<!--.*?-->', '', 'g');
  s := regexp_replace(s, '<(?!/?(b|strong|i|em|u|ul|ol|li|br|div|p)[\s/>])[^>]*>', '', 'gi');
  s := regexp_replace(s, '<(/?)(b|strong|i|em|u|ul|ol|li|br|div|p)[\s/][^>]*>', '<\1\2>', 'gi');
  return left(s, 30000);
end $$;

-- 3) attività del report ---------------------------------------------------------------------------------------
create or replace function public._team_cap(p jsonb) returns jsonb
language plpgsql set search_path = public as $$
/* (3o) attività: più tag, stato, testo formattato, link con anteprima, allegati, origine del riporto */
declare o jsonb := '[]'::jsonb; e jsonb; y jsonb; t text; x text; k text; v_id text; m jsonb; ks jsonb; s text; xh text; l jsonb; f jsonb; og jsonb; u uuid := auth.uid();
begin
  if p is null or jsonb_typeof(p) <> 'array' then return o; end if;
  if jsonb_array_length(p) > 40 then raise exception 'TEAM: troppe attività (al massimo 40 per giorno)'; end if;
  for e in select * from jsonb_array_elements(p) loop
    if jsonb_typeof(e) <> 'object' then continue; end if;
    t := left(btrim(coalesce(e ->> 't', '')), 160); x := left(coalesce(e ->> 'x', ''), 8000); v_id := coalesce(e ->> 'id', '');
    xh := case when jsonb_typeof(e -> 'xh') = 'string' then public._team_html(e ->> 'xh') else '' end;
    l := '[]'::jsonb; f := '[]'::jsonb;
    if jsonb_typeof(e -> 'l') = 'array' then
      if jsonb_array_length(e -> 'l') > 10 then raise exception 'TEAM: al massimo 10 link per attività'; end if;
      for y in select * from jsonb_array_elements(e -> 'l') loop
        if coalesce(y ->> 'url', '') !~* '^https?://[^\s]+$' or length(y ->> 'url') > 2000 then raise exception 'TEAM: link non valido (deve iniziare con https://)'; end if;
        l := l || jsonb_build_array(jsonb_build_object('url', y ->> 'url', 't', left(coalesce(y ->> 't', ''), 200))
          || case when jsonb_typeof(y -> 'p') = 'object' then jsonb_build_object('p', jsonb_build_object(
               'titolo', left(coalesce(y -> 'p' ->> 'titolo', ''), 300), 'descr', left(coalesce(y -> 'p' ->> 'descr', ''), 600),
               'sito', left(coalesce(y -> 'p' ->> 'sito', ''), 120),
               'img', case when coalesce(y -> 'p' ->> 'img', '') ~ '^anteprime/[0-9a-f]{16,64}\.(jpg|png|webp|gif)$' then y -> 'p' ->> 'img' else '' end)) else '{}'::jsonb end);
      end loop;
    end if;
    if jsonb_typeof(e -> 'f') = 'array' then
      if jsonb_array_length(e -> 'f') > 10 then raise exception 'TEAM: al massimo 10 allegati per attività'; end if;
      for y in select * from jsonb_array_elements(e -> 'f') loop
        if u is null or coalesce(y ->> 'path', '') not like u::text || '/%' or (y ->> 'path') like '%..%' then raise exception 'TEAM: allegato non valido'; end if;
        if coalesce((y ->> 'size')::bigint, 0) > 3145728 then raise exception 'TEAM: ogni allegato può pesare al massimo 3 MB'; end if;
        f := f || jsonb_build_array(jsonb_build_object('path', y ->> 'path', 'nome', left(coalesce(y ->> 'nome', ''), 200),
               'size', coalesce((y ->> 'size')::bigint, 0), 'tipo', left(coalesce(y ->> 'tipo', ''), 120)));
      end loop;
    end if;
    if t = '' and btrim(x) = '' and jsonb_array_length(l) = 0 and jsonb_array_length(f) = 0 then continue; end if;
    if v_id !~ '^[a-z0-9]{4,16}$' then v_id := substr(md5(random()::text || clock_timestamp()::text), 1, 8); end if;
    ks := coalesce((select jsonb_agg(z.v order by z.n) from (
            select a.v, min(a.n) as n from jsonb_array_elements_text(case when jsonb_typeof(e -> 'ks') = 'array' then e -> 'ks' else '[]'::jsonb end) with ordinality a(v, n)
             where a.v ~ '^[a-z0-9_-]{1,24}$' group by a.v order by min(a.n) limit 5) z), '[]'::jsonb);
    k := coalesce(e ->> 'k', '');
    if jsonb_array_length(ks) = 0 and k ~ '^[a-z0-9_-]{1,24}$' then ks := jsonb_build_array(k); end if;
    k := coalesce(ks ->> 0, '');
    s := coalesce(e ->> 's', ''); if s not in ('', 'fatto', 'operativo', 'attesa', 'concluso') then s := ''; end if;
    og := case when jsonb_typeof(e -> 'o') = 'object' and coalesce(e -> 'o' ->> 's', '') ~ '^\d{4}-\d{2}-\d{2}$' and coalesce(e -> 'o' ->> 'id', '') ~ '^[a-z0-9]{4,16}$'
               then jsonb_build_object('s', e -> 'o' ->> 's', 'id', e -> 'o' ->> 'id') end;
    m := case when jsonb_typeof(e -> 'm') = 'array'
           then coalesce((select jsonb_agg(z.v) from (select distinct v from jsonb_array_elements_text(e -> 'm') v where v ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' limit 10) z), '[]'::jsonb)
           else '[]'::jsonb end;
    o := o || jsonb_build_array(jsonb_build_object('id', v_id, 't', t, 'k', k, 'x', x, 'm', m)
      || case when jsonb_array_length(ks) > 0 then jsonb_build_object('ks', ks) else '{}'::jsonb end
      || case when s <> '' then jsonb_build_object('s', s) else '{}'::jsonb end
      || case when xh <> '' then jsonb_build_object('xh', xh) else '{}'::jsonb end
      || case when jsonb_array_length(l) > 0 then jsonb_build_object('l', l) else '{}'::jsonb end
      || case when jsonb_array_length(f) > 0 then jsonb_build_object('f', f) else '{}'::jsonb end
      || case when og is not null then jsonb_build_object('o', og) else '{}'::jsonb end);
  end loop;
  return o;
end $$;

-- una scheda rimasta alla v4.36 manda le attività senza i campi nuovi: si tengono quelli già salvati (stesso id)
create or replace function public._team_cap_unisci(p_new jsonb, p_old jsonb) returns jsonb
language sql immutable set search_path = public as $$
  select coalesce(jsonb_agg(n.e || coalesce((select o.e - 'id' - 't' - 'k' - 'x' - 'm' from jsonb_array_elements(coalesce(p_old, '[]'::jsonb)) o(e)
                                              where o.e ->> 'id' = n.e ->> 'id' limit 1), '{}'::jsonb) order by n.i), '[]'::jsonb)
    from jsonb_array_elements(coalesce(p_new, '[]'::jsonb)) with ordinality n(e, i)
$$;

create or replace function public.team_report_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3o) attività con tag, stato, testo formattato, link e file; v < 3 non cancella i campi nuovi */
declare r public.team_report; old public.team_report; u uuid := auth.uid(); v_s date := nullif(p ->> 'settimana', '')::date; v_g jsonb := coalesce(p -> 'giorni', '{}'::jsonb);
  v_stato text := coalesce(nullif(p ->> 'stato', ''), 'bozza'); k text; v_ver int := coalesce(nullif(p ->> 'v', '')::int, 1); v_v2 boolean := v_ver >= 2;
  v_o jsonb := '{}'::jsonb; v_d jsonb; v_cap jsonb; v_att text; v_modo text; v_sett jsonb; e jsonb; v_rif text; v_vivi text[] := '{}'::text[];
begin
  perform public._team_solo();
  if v_s is null or extract(isodow from v_s) <> 1 then raise exception 'TEAM: la settimana parte dal lunedì'; end if;
  if v_stato not in ('bozza','inviato') then raise exception 'TEAM: stato non valido'; end if;
  if jsonb_typeof(v_g) <> 'object' or octet_length(v_g::text) > 1500000 then raise exception 'TEAM: contenuto del report non valido o troppo lungo'; end if;
  if octet_length(coalesce(p -> 'attivita', '[]'::jsonb)::text) > 600000 then raise exception 'TEAM: contenuto del report troppo lungo'; end if;
  select * into old from public.team_report where user_id = u and settimana = v_s;
  for k in select jsonb_object_keys(v_g) loop
    if k !~ '^\d{4}-\d{2}-\d{2}$' or k::date < v_s or k::date > v_s + 6 then raise exception 'TEAM: giorno fuori dalla settimana (%)', k; end if;
    v_d := v_g -> k; if jsonb_typeof(v_d) <> 'object' then continue; end if;
    v_att := left(coalesce(v_d ->> 'att', ''), 20000);
    v_cap := case when v_v2 then public._team_cap(v_d -> 'cap') else coalesce(old.giorni -> k -> 'cap', '[]'::jsonb) end;
    if v_v2 and v_ver < 3 then v_cap := public._team_cap_unisci(v_cap, old.giorni -> k -> 'cap'); end if;
    if btrim(v_att) <> '' or jsonb_array_length(v_cap) > 0 then
      v_o := v_o || jsonb_build_object(k, (case when btrim(v_att) <> '' then jsonb_build_object('att', v_att) else '{}'::jsonb end)
                                        || (case when jsonb_array_length(v_cap) > 0 then jsonb_build_object('cap', v_cap) else '{}'::jsonb end));
    end if;
  end loop;
  if v_v2 then
    v_modo := coalesce(nullif(p ->> 'modo', ''), 'giorni'); v_sett := public._team_cap(p -> 'attivita');
    if v_ver < 3 then v_sett := public._team_cap_unisci(v_sett, old.attivita); end if;
    if v_modo not in ('giorni','settimana') then raise exception 'TEAM: modo del report non valido'; end if;
  else
    v_modo := coalesce(old.modo, 'giorni'); v_sett := coalesce(old.attivita, '[]'::jsonb);
    for k in select jsonb_object_keys(coalesce(old.giorni, '{}'::jsonb)) loop
      if not (v_o ? k) and jsonb_array_length(coalesce(old.giorni -> k -> 'cap', '[]'::jsonb)) > 0 then v_o := v_o || jsonb_build_object(k, jsonb_build_object('cap', old.giorni -> k -> 'cap')); end if;
    end loop;
  end if;
  insert into public.team_report (user_id, settimana, stato, giorni, sintesi, inviato_il, modo, attivita)
  values (u, v_s, v_stato, v_o, left(coalesce(p ->> 'sintesi', ''), 20000), case when v_stato = 'inviato' then now() end, v_modo, v_sett)
  on conflict (user_id, settimana) do update set stato = excluded.stato, giorni = excluded.giorni, sintesi = excluded.sintesi, modo = excluded.modo, attivita = excluded.attivita,
    inviato_il = case when excluded.stato = 'inviato' then coalesce(public.team_report.inviato_il, now()) else null end, updated_at = now()
  returning * into r;
  -- menzioni: partono quando chi scrive salva o invia, non con il salvataggio automatico della bozza
  if v_v2 and (coalesce((p ->> 'notifica')::boolean, false) or v_stato = 'inviato') then
    for k, e in select g.key, c.value from jsonb_each(r.giorni) g, jsonb_array_elements(coalesce(g.value -> 'cap', '[]'::jsonb)) c
                union all select null, c.value from jsonb_array_elements(r.attivita) c loop
      if jsonb_array_length(coalesce(e -> 'm', '[]'::jsonb)) > 0 then
        v_rif := r.id::text || ':' || (e ->> 'id');
        perform public._menzioni_sync('report', v_rif, array(select v::uuid from jsonb_array_elements_text(e -> 'm') v), e ->> 't', e ->> 'x',
          jsonb_build_object('tag', e ->> 'k', 'giorno', k, 'settimana', v_s, 'tags', coalesce(e -> 'ks', '[]'::jsonb), 'stato', coalesce(e ->> 's', ''),
                             'xh', coalesce(e ->> 'xh', ''), 'l', coalesce(e -> 'l', '[]'::jsonb), 'f', coalesce(e -> 'f', '[]'::jsonb)));
        v_vivi := v_vivi || v_rif;
      end if;
    end loop;
    delete from public.notifiche where tipo = 'menzione' and rif in
      (select m.id::text from public.menzioni m where m.ambito = 'report' and m.autore = u and m.rif like r.id::text || ':%' and not (m.rif = any(v_vivi)));
    delete from public.menzioni m where m.ambito = 'report' and m.autore = u and m.rif like r.id::text || ':%' and not (m.rif = any(v_vivi));
  end if;
  return jsonb_build_object('id', r.id, 'stato', r.stato, 'giorni', r.giorni, 'sintesi', r.sintesi, 'inviato_il', r.inviato_il, 'updated_at', r.updated_at, 'modo', r.modo, 'attivita', r.attivita);
end $$;

-- 4) note e segnalazioni: testo formattato ------------------------------------------------------------------
create or replace function public._team_nota_json(n public.team_note) returns jsonb
language sql stable as $$
  select jsonb_build_object('id', n.id, 'user_id', n.user_id, 'settimana', n.settimana, 'giorno', n.giorno, 'tipo', n.tipo, 'titolo', n.titolo, 'testo', n.testo,
    'testo_h', n.testo_h, 'priorita', n.priorita, 'link', n.link, 'allegati', n.allegati, 'chiusa', n.chiusa, 'supsis_il', n.supsis_il, 'supsis_rif', n.supsis_rif,
    'created_at', n.created_at, 'updated_at', n.updated_at)
$$;

create or replace function public.team_nota_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3o) testo formattato (testo_h); una scheda v4.36 che cambia il testo semplice azzera quello formattato */
declare n public.team_note; u uuid := auth.uid(); v_id uuid := nullif(p ->> 'id', '')::uuid; v_s date := nullif(p ->> 'settimana', '')::date;
  v_tipo text := coalesce(nullif(p ->> 'tipo', ''), 'nota'); v_pr text := coalesce(nullif(p ->> 'priorita', ''), 'media');
  v_link jsonb := coalesce(p -> 'link', '[]'::jsonb); v_all jsonb := coalesce(p -> 'allegati', '[]'::jsonb); x jsonb;
  v_h text := case when p ? 'testo_h' then public._team_html(p ->> 'testo_h') end;
begin
  perform public._team_solo();
  if btrim(coalesce(p ->> 'testo', '')) = '' then raise exception 'TEAM: scrivi il testo'; end if;
  if v_tipo not in ('nota','segnalazione') then raise exception 'TEAM: tipo non valido'; end if;
  if v_pr not in ('alta','media','bassa') then raise exception 'TEAM: priorità non valida'; end if;
  if v_tipo = 'segnalazione' and btrim(coalesce(p ->> 'titolo', '')) = '' then raise exception 'TEAM: dai un titolo alla segnalazione'; end if;
  if jsonb_typeof(v_link) <> 'array' or jsonb_array_length(v_link) > 10 then raise exception 'TEAM: al massimo 10 link'; end if;
  for x in select * from jsonb_array_elements(v_link) loop
    if coalesce(x ->> 'url', '') !~* '^https?://[^\s]+$' or length(x ->> 'url') > 2000 then raise exception 'TEAM: link non valido (deve iniziare con https://)'; end if;
  end loop;
  if jsonb_typeof(v_all) <> 'array' or jsonb_array_length(v_all) > 10 then raise exception 'TEAM: al massimo 10 allegati'; end if;
  for x in select * from jsonb_array_elements(v_all) loop
    if coalesce(x ->> 'path', '') not like u::text || '/%' or (x ->> 'path') like '%..%' then raise exception 'TEAM: allegato non valido'; end if;
    if coalesce((x ->> 'size')::bigint, 0) > 3145728 then raise exception 'TEAM: ogni allegato può pesare al massimo 3 MB'; end if;
  end loop;
  if v_id is null then
    if v_s is null or extract(isodow from v_s) <> 1 then raise exception 'TEAM: la settimana parte dal lunedì'; end if;
    insert into public.team_note (user_id, settimana, giorno, tipo, titolo, testo, testo_h, priorita, link, allegati, chiusa)
    values (u, v_s, nullif(p ->> 'giorno', '')::date, v_tipo, left(btrim(coalesce(p ->> 'titolo', '')), 200), left(p ->> 'testo', 20000), coalesce(v_h, ''), v_pr, v_link, v_all,
            coalesce((p ->> 'chiusa')::boolean, false))
    returning * into n;
  else
    update public.team_note set giorno = nullif(p ->> 'giorno', '')::date, titolo = left(btrim(coalesce(p ->> 'titolo', '')), 200), testo = left(p ->> 'testo', 20000),
           testo_h = coalesce(v_h, case when left(p ->> 'testo', 20000) = testo then testo_h else '' end),
           priorita = v_pr, link = v_link, allegati = v_all, chiusa = coalesce((p ->> 'chiusa')::boolean, chiusa), updated_at = now()
     where id = v_id and user_id = u returning * into n;
    if n.id is null then raise exception 'TEAM: nota non trovata'; end if;
  end if;
  return public._team_nota_json(n);
end $$;

create or replace function public.team_menzioni_imposta(p_ambito text, p_rif text, p_ids uuid[]) returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3o) al taggato di una nota arrivano anche testo formattato, link e allegati */
declare u uuid := auth.uid(); n public.team_note; v public.team_voci; d public.team_dipendenti; k int;
begin
  perform public._team_solo();
  if p_rif is null or p_rif !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then raise exception 'TEAM: riferimento non valido'; end if;
  if p_ambito in ('nota','segnalazione') then
    select * into n from public.team_note where id = p_rif::uuid and user_id = u and tipo = p_ambito;
    if not found then raise exception 'TEAM: nota non trovata'; end if;
    k := public._menzioni_sync(p_ambito, p_rif, p_ids, n.titolo, n.testo, jsonb_build_object('priorita', n.priorita, 'settimana', n.settimana, 'giorno', n.giorno,
           'xh', n.testo_h, 'l', n.link, 'f', n.allegati));
  elsif p_ambito = 'voce' then
    select * into v from public.team_voci where id = p_rif::uuid; if not found then raise exception 'TEAM: voce non trovata'; end if;
    select * into d from public.team_dipendenti where id = v.dipendente_id;
    if not (public.is_admin() or d.user_id is not distinct from u) then raise exception 'TEAM: puoi taggare solo nelle tue richieste' using errcode = '42501'; end if;
    -- il motivo riservato (malattia, Legge 104) non passa: al collega arriva «assente»
    k := public._menzioni_sync('voce', p_rif, p_ids, case when v.tipo in ('malattia','l104') then 'assente' else v.tipo end, v.nota,
      jsonb_build_object('dal', v.dal, 'al', v.al, 'ore', v.ore, 'di', btrim(d.nome || ' ' || d.cognome)));
  else raise exception 'TEAM: ambito non valido';
  end if;
  return jsonb_build_object('ok', true, 'nuove', k);
end $$;

-- 5) commenti e risposte -------------------------------------------------------------------------------------------
create table if not exists public.team_commenti (
  id uuid primary key default gen_random_uuid(),
  ambito text not null check (ambito in ('report','nota','segnalazione')),
  rif text not null,                                      -- report: <id report>:<id attività>; nota e segnalazione: id
  proprietario uuid not null,                             -- autore dell'elemento commentato
  autore uuid not null,
  testo text not null default '',
  testo_h text not null default '',
  link jsonb not null default '[]'::jsonb,
  allegati jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  eliminato_il timestamptz
);
create index if not exists team_commenti_rif on public.team_commenti (ambito, rif, created_at);
create index if not exists team_commenti_autore on public.team_commenti (autore);
alter table public.team_commenti enable row level security;
revoke all on public.team_commenti from public, anon, authenticated;
grant select, insert, update, delete on public.team_commenti to service_role;

-- chi ha scritto l'elemento (null se non esiste più)
create or replace function public._team_elemento(p_ambito text, p_rif text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare r public.team_report; v_cap text; o uuid;
begin
  if p_ambito = 'report' then
    if coalesce(p_rif, '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[a-z0-9]{4,16}$' then return null; end if;
    select * into r from public.team_report where id = split_part(p_rif, ':', 1)::uuid; if r.id is null then return null; end if;
    v_cap := split_part(p_rif, ':', 2);
    if exists (select 1 from jsonb_each(r.giorni) g, jsonb_array_elements(coalesce(g.value -> 'cap', '[]'::jsonb)) c where c.value ->> 'id' = v_cap)
       or exists (select 1 from jsonb_array_elements(coalesce(r.attivita, '[]'::jsonb)) c where c.value ->> 'id' = v_cap) then return r.user_id; end if;
    return null;
  elsif p_ambito in ('nota','segnalazione') then
    if coalesce(p_rif, '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return null; end if;
    select user_id into o from public.team_note where id = p_rif::uuid and tipo = p_ambito; return o;
  end if;
  return null;
end $$;

-- chi vede una conversazione: amministratori, autore dell'elemento, taggati nell'elemento o nella conversazione, chi ha commentato
create or replace function public._team_thread_vede(p_ambito text, p_rif text, p_owner uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and public.is_staff() and (public.is_admin() or p_owner = auth.uid()
    or exists (select 1 from public.menzioni m where m.utente = auth.uid()
                and ((m.ambito = p_ambito and m.rif = p_rif) or (m.ambito = 'commento' and m.extra ->> 'thread' = p_ambito || '|' || p_rif)))
    or exists (select 1 from public.team_commenti c where c.ambito = p_ambito and c.rif = p_rif and c.autore = auth.uid()))
$$;

-- titolo dell'elemento (per gli avvisi e per chi viene taggato in un commento)
create or replace function public._team_elemento_titolo(p_ambito text, p_rif text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r public.team_report; n public.team_note; e jsonb; v_cap text;
begin
  if p_ambito = 'report' then
    select * into r from public.team_report where id = split_part(p_rif, ':', 1)::uuid; v_cap := split_part(p_rif, ':', 2);
    select c.value into e from (select c.value from jsonb_each(coalesce(r.giorni, '{}'::jsonb)) g, jsonb_array_elements(coalesce(g.value -> 'cap', '[]'::jsonb)) c
                                 union all select c.value from jsonb_array_elements(coalesce(r.attivita, '[]'::jsonb)) c) c where c.value ->> 'id' = v_cap limit 1;
    return jsonb_build_object('titolo', coalesce(nullif(btrim(e ->> 't'), ''), left(coalesce(e ->> 'x', ''), 140)), 'tag', coalesce(e ->> 'k', ''), 'f', coalesce(e -> 'f', '[]'::jsonb),
                              'settimana', r.settimana);
  end if;
  select * into n from public.team_note where id = p_rif::uuid;
  return jsonb_build_object('titolo', coalesce(nullif(btrim(n.titolo), ''), left(n.testo, 140)), 'f', n.allegati, 'settimana', n.settimana, 'priorita', n.priorita);
end $$;

create or replace function public._team_commento_json(c public.team_commenti) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', c.id, 'ambito', c.ambito, 'rif', c.rif, 'autore_id', c.autore, 'mio', c.autore = auth.uid(),
    'autore', coalesce((select btrim(coalesce(p.nome, '') || ' ' || coalesce(p.cognome, '')) from public.utenti_profilo p where p.user_id = c.autore), ''),
    'at', c.created_at, 'modificato', c.updated_at > c.created_at + interval '5 seconds', 'eliminato', c.eliminato_il is not null)
  || case when c.eliminato_il is null then jsonb_build_object('testo', c.testo, 'testo_h', c.testo_h, 'link', c.link, 'allegati', c.allegati) else '{}'::jsonb end
$$;

create or replace function public.team_commenti(p_ambito text, p_rif text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare o uuid;
begin
  perform public._team_solo();
  o := public._team_elemento(p_ambito, p_rif); if o is null then raise exception 'TEAM: elemento non trovato'; end if;
  if not public._team_thread_vede(p_ambito, p_rif, o) then raise exception 'TEAM: conversazione riservata' using errcode = '42501'; end if;
  return jsonb_build_object('proprietario', o, 'righe', coalesce((select jsonb_agg(public._team_commento_json(c) order by c.created_at)
            from public.team_commenti c where c.ambito = p_ambito and c.rif = p_rif), '[]'::jsonb));
end $$;

-- quanti commenti ha ogni elemento (solo le conversazioni che chi chiede può leggere): per i pulsanti «Commenti (n)»
create or replace function public.team_commenti_conteggi(p_ambito text, p_rifs text[]) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._team_solo();
  if coalesce(array_length(p_rifs, 1), 0) > 400 then raise exception 'TEAM: troppi elementi'; end if;
  return coalesce((select jsonb_object_agg(x.rif, x.n) from (
      select c.rif, count(*) filter (where c.eliminato_il is null) as n, min(c.proprietario::text)::uuid as o
        from public.team_commenti c where c.ambito = p_ambito and c.rif = any(p_rifs) group by c.rif) x
     where x.n > 0 and public._team_thread_vede(p_ambito, x.rif, x.o)), '{}'::jsonb);
end $$;

create or replace function public.team_commento_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid(); c public.team_commenti; o uuid; v_id uuid := nullif(p ->> 'id', '')::uuid; v_amb text := coalesce(p ->> 'ambito', ''); v_rif text := coalesce(p ->> 'rif', '');
  v_link jsonb := coalesce(p -> 'link', '[]'::jsonb); v_all jsonb := coalesce(p -> 'allegati', '[]'::jsonb); x jsonb; v_ids uuid[]; v_tit jsonb; v_nome text; w uuid; nuovo boolean := v_id is null;
begin
  perform public._team_solo();
  if v_id is not null then
    select * into c from public.team_commenti where id = v_id;
    if c.id is null or c.eliminato_il is not null then raise exception 'TEAM: commento non trovato'; end if;
    if c.autore <> u then raise exception 'TEAM: puoi modificare solo i tuoi commenti' using errcode = '42501'; end if;
    v_amb := c.ambito; v_rif := c.rif;
  end if;
  o := public._team_elemento(v_amb, v_rif); if o is null then raise exception 'TEAM: elemento non trovato (salva prima l''attività)'; end if;
  if not public._team_thread_vede(v_amb, v_rif, o) then raise exception 'TEAM: conversazione riservata' using errcode = '42501'; end if;
  if jsonb_typeof(v_link) <> 'array' or jsonb_array_length(v_link) > 10 then raise exception 'TEAM: al massimo 10 link'; end if;
  for x in select * from jsonb_array_elements(v_link) loop
    if coalesce(x ->> 'url', '') !~* '^https?://[^\s]+$' or length(x ->> 'url') > 2000 then raise exception 'TEAM: link non valido (deve iniziare con https://)'; end if;
  end loop;
  if jsonb_typeof(v_all) <> 'array' or jsonb_array_length(v_all) > 10 then raise exception 'TEAM: al massimo 10 allegati'; end if;
  for x in select * from jsonb_array_elements(v_all) loop
    if coalesce(x ->> 'path', '') not like u::text || '/%' or (x ->> 'path') like '%..%' then raise exception 'TEAM: allegato non valido'; end if;
    if coalesce((x ->> 'size')::bigint, 0) > 3145728 then raise exception 'TEAM: ogni allegato può pesare al massimo 3 MB'; end if;
  end loop;
  if btrim(coalesce(p ->> 'testo', '')) = '' and jsonb_array_length(v_link) = 0 and jsonb_array_length(v_all) = 0 then raise exception 'TEAM: scrivi il commento'; end if;
  if nuovo then
    if (select count(*) from public.team_commenti where ambito = v_amb and rif = v_rif) >= 500 then raise exception 'TEAM: conversazione troppo lunga'; end if;
    insert into public.team_commenti (ambito, rif, proprietario, autore, testo, testo_h, link, allegati)
    values (v_amb, v_rif, o, u, left(coalesce(p ->> 'testo', ''), 8000), public._team_html(p ->> 'testo_h'), v_link, v_all) returning * into c;
  else
    update public.team_commenti set testo = left(coalesce(p ->> 'testo', ''), 8000), testo_h = public._team_html(p ->> 'testo_h'), link = v_link, allegati = v_all, updated_at = now()
     where id = v_id returning * into c;
  end if;
  -- menzioni nel commento: chi è taggato entra nella conversazione
  v_tit := public._team_elemento_titolo(v_amb, v_rif);
  v_ids := array(select v::uuid from jsonb_array_elements_text(case when jsonb_typeof(p -> 'm') = 'array' then p -> 'm' else '[]'::jsonb end) v
                  where v ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  perform public._menzioni_sync('commento', c.id::text, v_ids, v_tit ->> 'titolo', c.testo,
    jsonb_build_object('thread', v_amb || '|' || v_rif, 'ambito', v_amb, 'rif', v_rif, 'tag', coalesce(v_tit ->> 'tag', ''), 'settimana', v_tit ->> 'settimana',
                       'xh', c.testo_h, 'l', c.link, 'f', coalesce(v_tit -> 'f', '[]'::jsonb) || c.allegati));
  -- avviso a chi partecipa (autore dell'elemento, chi ha commentato, chi è taggato nell'elemento), solo per i commenti nuovi
  if nuovo then
    select btrim(coalesce(nome, '') || ' ' || coalesce(cognome, '')) into v_nome from public.utenti_profilo where user_id = u;
    for w in select distinct z.x from (
        select o as x union select autore from public.team_commenti where ambito = v_amb and rif = v_rif and eliminato_il is null
        union select utente from public.menzioni where ambito = v_amb and rif = v_rif
        union select utente from public.menzioni where ambito = 'commento' and extra ->> 'thread' = v_amb || '|' || v_rif) z
      where z.x is not null and z.x <> u and not (z.x = any(v_ids))
        and exists (select 1 from public.utenti_profilo pp where pp.user_id = z.x and pp.tipo = 'team' and not pp.sospeso) loop
      insert into public.notifiche (tipo, cliente, voce, numero, metodo, autore, per, rif, chiave)
      values ('commento', nullif(v_nome, ''), left(coalesce(v_tit ->> 'titolo', ''), 140), v_amb || '|' || v_rif, v_amb, u, w, c.id::text, 'commento:' || c.id || ':' || w)
      on conflict (chiave) do nothing;
    end loop;
  end if;
  return public._team_commento_json(c);
end $$;

create or replace function public.team_commento_elimina(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.team_commenti; v_all jsonb;
begin
  perform public._team_solo();
  select * into c from public.team_commenti where id = p_id;
  if c.id is null or c.eliminato_il is not null then raise exception 'TEAM: commento non trovato'; end if;
  if c.autore <> auth.uid() and not public.is_admin() then raise exception 'TEAM: puoi eliminare solo i tuoi commenti' using errcode = '42501'; end if;
  v_all := c.allegati;
  update public.team_commenti set eliminato_il = now(), testo = '', testo_h = '', link = '[]'::jsonb, allegati = '[]'::jsonb, updated_at = now() where id = p_id;
  delete from public.notifiche where (tipo = 'commento' and rif = p_id::text)
     or (tipo = 'menzione' and rif in (select m.id::text from public.menzioni m where m.ambito = 'commento' and m.rif = p_id::text));
  delete from public.menzioni where ambito = 'commento' and rif = p_id::text;
  return jsonb_build_object('ok', true, 'allegati', v_all);
end $$;

-- 6) menzioni ricevute: anche il riferimento (per aprire la conversazione) e i commenti --------------------------------
create or replace function public.team_menzioni(p_n int default 50) returns jsonb
language plpgsql stable security definer set search_path = public as $$
/* (3o) */
declare u uuid := auth.uid();
begin
  perform public._team_solo();
  return jsonb_build_object(
    'righe', coalesce((select jsonb_agg(x.j order by x.id desc) from (
        select m.id, jsonb_build_object('id', m.id, 'at', m.at, 'ambito', m.ambito, 'rif', m.rif, 'titolo', m.titolo, 'testo', m.testo, 'extra', m.extra, 'letta', m.letto_il is not null,
                 'autore', btrim(coalesce(p.nome, '') || ' ' || coalesce(p.cognome, '')), 'autore_id', m.autore) as j
          from public.menzioni m left join public.utenti_profilo p on p.user_id = m.autore
         where m.utente = u and case m.ambito
                 when 'report' then public._team_elemento('report', m.rif) is not null
                 when 'voce' then exists (select 1 from public.team_voci v where v.id::text = m.rif)
                 when 'commento' then exists (select 1 from public.team_commenti c where c.id::text = m.rif and c.eliminato_il is null)
                 else exists (select 1 from public.team_note n where n.id::text = m.rif) end
         order by m.id desc limit greatest(1, least(coalesce(p_n, 50), 200))) x), '[]'::jsonb),
    'non_lette', (select count(*) from public.menzioni m where m.utente = u and m.letto_il is null));
end $$;

-- 7) avvisi: «commento» solo al destinatario -------------------------------------------------------------------------
create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  /* (3o) */
  select n.autore is distinct from auth.uid() and case
    when n.tipo in ('menzione', 'commento') then coalesce(n.per = auth.uid(), false) and public.is_staff()
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;

-- 8) file del bucket «team»: anche a chi vede l'elemento a cui sono allegati ------------------------------------------
create or replace function public._team_file_vede(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and public.is_staff() and (
       (storage.foldername(p_name))[1] = auth.uid()::text or public.is_admin()
    or p_name ~ '^anteprime/[0-9a-f]{16,64}\.(jpg|png|webp|gif)$'
    or exists (select 1 from public.menzioni m where m.utente = auth.uid() and coalesce(m.extra -> 'f', '[]'::jsonb) @> jsonb_build_array(jsonb_build_object('path', p_name)))
    or exists (select 1 from public.team_commenti c where c.eliminato_il is null and c.allegati @> jsonb_build_array(jsonb_build_object('path', p_name))
                and public._team_thread_vede(c.ambito, c.rif, c.proprietario)))
$$;
drop policy if exists team_file_read on storage.objects;
create policy team_file_read on storage.objects for select to authenticated
  using (bucket_id = 'team' and (select public.is_staff()) and public._team_file_vede(name));

-- 9) richieste su giorni sparsi: un gruppo di voci, deciso in blocco --------------------------------------------------
create or replace function public._team_voce_json(v public.team_voci, p_vede boolean, p_mia boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  /* (3o) gruppo */
  select jsonb_build_object('id', v.id, 'dipendente_id', v.dipendente_id, 'tipo', case when p_vede then v.tipo else 'assente' end,
           'dal', v.dal, 'al', v.al, 'ore', v.ore, 'stato', v.stato, 'mia', p_mia, 'gruppo', v.gruppo)
      || case when p_vede then jsonb_build_object('dalle', to_char(v.dalle, 'HH24:MI'), 'alle', to_char(v.alle, 'HH24:MI'), 'origine', v.origine, 'nota', v.nota,
           'motivo', v.motivo, 'inviata', v.inviata, 'creato_il', v.creato_il, 'deciso_il', v.deciso_il) else '{}'::jsonb end
$$;

create or replace function public.team_voce_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3o) gruppo: voci della stessa richiesta su giorni sparsi */
declare a boolean; u uuid := auth.uid(); mio uuid; v public.team_voci; old public.team_voci;
  v_id uuid := nullif(p ->> 'id', '')::uuid; v_dip uuid; v_tipo text := coalesce(p ->> 'tipo', '');
  v_dal date := nullif(p ->> 'dal', '')::date; v_al date := nullif(p ->> 'al', '')::date; v_ore numeric := nullif(p ->> 'ore', '')::numeric;
  v_dalle time := nullif(p ->> 'dalle', '')::time; v_alle time := nullif(p ->> 'alle', '')::time; v_stato text; v_or text; conf text;
  v_gr uuid := nullif(p ->> 'gruppo', '')::uuid;
begin
  perform public._team_solo(); a := public.is_admin();
  select id into mio from public.team_dipendenti where user_id = u;
  if v_id is not null then
    select * into old from public.team_voci where id = v_id;
    if old.id is null then raise exception 'TEAM: voce non trovata'; end if;
    v_dip := old.dipendente_id; v_gr := old.gruppo;
  else
    v_dip := coalesce(nullif(p ->> 'dipendente_id', '')::uuid, mio);
  end if;
  if v_dip is null then raise exception 'TEAM: non sei ancora nell''elenco dei dipendenti'; end if;
  if not a and v_dip is distinct from mio then raise exception 'TEAM: puoi inserire solo le tue voci' using errcode = '42501'; end if;
  if not exists (select 1 from public.team_dipendenti where id = v_dip) then raise exception 'TEAM: dipendente non trovato'; end if;
  if v_id is null and v_gr is not null and exists (select 1 from public.team_voci g where g.gruppo = v_gr and (g.dipendente_id <> v_dip or g.creato_da is distinct from u)) then
    raise exception 'TEAM: gruppo di giorni non valido';
  end if;
  if v_tipo not in ('ferie','permesso','malattia','l104','recupero','straordinario','lavorato') then raise exception 'TEAM: tipo non valido'; end if;
  if v_dal is null then raise exception 'TEAM: indica il giorno'; end if;
  v_al := coalesce(v_al, v_dal);
  if v_al < v_dal then raise exception 'TEAM: la data di fine viene prima di quella di inizio'; end if;
  if v_al - v_dal > 92 then raise exception 'TEAM: periodo troppo lungo (al massimo 3 mesi per voce)'; end if;
  if v_ore is not null and (v_ore <= 0 or v_ore > 24) then raise exception 'TEAM: ore non valide'; end if;
  if v_tipo in ('straordinario','lavorato') then
    if v_ore is null then raise exception 'TEAM: indica le ore'; end if;
    v_al := v_dal;
  end if;
  if v_dalle is not null and v_alle is not null and v_alle <= v_dalle then raise exception 'TEAM: l''orario di fine viene prima di quello di inizio'; end if;
  if v_id is not null and not a and not (old.stato = 'richiesta' or (old.tipo = 'malattia' and v_tipo = 'malattia')) then
    raise exception 'TEAM: questa voce è già stata decisa: per cambiarla chiedi a un amministratore';
  end if;
  if v_tipo not in ('straordinario','lavorato') and v_ore is null then
    select to_char(x.dal, 'DD/MM/YYYY') || case when x.al > x.dal then ' – ' || to_char(x.al, 'DD/MM/YYYY') else '' end into conf
      from public.team_voci x
     where x.dipendente_id = v_dip and x.id is distinct from v_id and x.stato in ('richiesta','approvata')
       and x.tipo not in ('straordinario','lavorato') and x.ore is null and x.dal <= v_al and x.al >= v_dal
     order by x.dal limit 1;
    if conf is not null then raise exception 'TEAM: in quel periodo c''è già un''assenza a giornata intera (%)', conf; end if;
  end if;
  v_stato := case when a then case when p ->> 'stato' = 'richiesta' then 'richiesta' else 'approvata' end
                  when v_tipo = 'malattia' then 'approvata' else 'richiesta' end;
  v_or := case when p ->> 'origine' in ('report','richiesta') then p ->> 'origine' when a and p ->> 'origine' in ('admin','import') then p ->> 'origine'
               when a and v_dip is distinct from mio then 'admin' else 'richiesta' end;
  if v_id is null then
    insert into public.team_voci (dipendente_id, tipo, dal, al, ore, dalle, alle, stato, origine, nota, creato_da, deciso_da, deciso_il, gruppo)
    values (v_dip, v_tipo, v_dal, v_al, v_ore, v_dalle, v_alle, v_stato, v_or, left(coalesce(p ->> 'nota', ''), 1000), u,
            case when v_stato = 'approvata' then u end, case when v_stato = 'approvata' then now() end, v_gr)
    returning * into v;
  else
    update public.team_voci set tipo = v_tipo, dal = v_dal, al = v_al, ore = v_ore, dalle = v_dalle, alle = v_alle, nota = left(coalesce(p ->> 'nota', ''), 1000),
           stato = case when a then v_stato else stato end,
           deciso_da = case when a and v_stato = 'approvata' and stato <> 'approvata' then u else deciso_da end,
           deciso_il = case when a and v_stato = 'approvata' and stato <> 'approvata' then now() else deciso_il end,
           updated_at = now()
     where id = v_id returning * into v;
  end if;
  return public._team_voce_json(v, true, v.dipendente_id is not distinct from mio);
end $$;

create or replace function public.team_gruppo_decidi(p_gruppo uuid, p_ok boolean, p_motivo text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare v public.team_voci; o jsonb := '[]'::jsonb;
begin
  perform public._team_admin();
  for v in update public.team_voci set stato = case when p_ok then 'approvata' else 'rifiutata' end, motivo = case when p_ok then '' else left(coalesce(p_motivo, ''), 500) end,
              deciso_da = auth.uid(), deciso_il = now(), updated_at = now()
            where gruppo = p_gruppo and stato in ('richiesta','approvata','rifiutata') returning * loop
    o := o || jsonb_build_array(public._team_voce_json(v, true, false));
  end loop;
  if jsonb_array_length(o) = 0 then raise exception 'TEAM: richiesta non trovata'; end if;
  return o;
end $$;

-- 10) permessi ----------------------------------------------------------------------------------------------------------
do $g$ declare f text; begin
  foreach f in array array['public._team_html(text)', 'public._team_cap_unisci(jsonb, jsonb)', 'public._team_elemento(text, text)', 'public._team_elemento_titolo(text, text)',
                           'public._team_commento_json(public.team_commenti)', 'public._team_thread_vede(text, text, uuid)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
  foreach f in array array['public.team_commenti(text, text)', 'public.team_commenti_conteggi(text, text[])', 'public.team_commento_salva(jsonb)', 'public.team_commento_elimina(uuid)', 'public.team_gruppo_decidi(uuid, boolean, text)',
                           'public.team_report_salva(jsonb)', 'public.team_nota_salva(jsonb)', 'public.team_menzioni_imposta(text, text, uuid[])', 'public.team_menzioni(integer)',
                           'public.team_voce_salva(jsonb)', 'public._team_file_vede(text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $g$;
-- _team_cap e _team_voce_json restano come prima (interne)
revoke all on function public._team_cap(jsonb) from public, anon, authenticated;

commit;

-- Verifica (attese: tutte true)
select
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'team_note' and column_name = 'testo_h')      as nota_formattata,
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'team_voci' and column_name = 'gruppo')       as voci_gruppo,
  (select relrowsecurity from pg_class where oid = 'public.team_commenti'::regclass)                                                          as commenti_rls,
  not has_table_privilege('authenticated', 'public.team_commenti', 'select')                                                                  as commenti_chiusi,
  has_function_privilege('authenticated', 'public.team_commento_salva(jsonb)', 'execute')                                                     as commenti_team,
  not has_function_privilege('anon', 'public.team_commento_salva(jsonb)', 'execute')                                                          as commenti_chiusi_anon,
  not has_function_privilege('authenticated', 'public._team_thread_vede(text, text, uuid)', 'execute')                                       as regola_interna,
  pg_get_functiondef('public._team_cap(jsonb)'::regprocedure) like '%(3o)%'                                                                   as attivita_3o,
  pg_get_functiondef('public._notifica_vede(public.notifiche)'::regprocedure) like '%(3o)%'                                                  as avvisi_3o,
  exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'team_file_read' and qual like '%_team_file_vede%') as file_3o,
  public._team_html('<b onclick="x">ok</b><script>alert(1)</script><img src=x onerror=y><u>s</u>') = '<b>ok</b><u>s</u>'                     as html_ripulito,
  (select count(*) from backup.funzioni_20261216_3o) = 9                                                                                      as copia_9_funzioni;
