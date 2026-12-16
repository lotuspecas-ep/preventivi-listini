-- =====================================================================
-- Copia Commissioni · patch 3p · Adeguamento ISTAT del canone, sospensione dell'assistenza dopo un insoluto,
-- traduzioni salvate nelle attività del report (app v4.38) · 16/12/2026
-- Progetto Supabase "preventivi" (udnnzbmtqpyidnazecdf).
-- Idempotente: si può rieseguire. SQL Editor → incolla tutto → Run.
-- Ritorno indietro: supabase_patch3p_indietro.sql
--
-- Perché (decisioni di Edoardo del 16/12/2026):
--   - ISTAT applicato a mano, non automatico. Clausola art. 4 del documento: dal primo rinnovo, al massimo una volta
--     l'anno, indice FOI, comunicazione scritta almeno 60 giorni prima; entro la decorrenza il cliente può disdire.
--     Lo registrano gli amministratori o l'autore del documento; aumenti e riduzioni.
--   - Sospensione dell'assistenza dopo un canone non pagato: mai automatica. Si propone dopo 30 giorni dalla scadenza,
--     si avvisa il cliente, dopo almeno 7 giorni la confermano l'autore del documento E un amministratore (se l'autore
--     è amministratore basta lui). Riprende da sola quando il canone risulta pagato. Su Stripe non cambia nulla.
--   - Traduzione delle attività del report in English, Türkçe, Deutsch, Italiano: si salva nell'attività.
--
-- Cosa cambia:
--   1) _team_cap: campo tr (traduzioni) nelle attività; team_report_salva: una scheda v4.37 (v = 3) non lo cancella.
--   2) _notifica_vede: avvisi «sospensione» agli amministratori e all'autore del documento.
--   3) lp_db_versione: l'app sa quali patch ci sono.
--   4) rinnovi.canoni (già prevista dalla 3n): rinnovo_istat, rinnovo_istat_annulla. Il canone nuovo lo calcola il
--      database: imponibile del canone in vigore × (1 + variazione), arrotondato al centesimo, più le spese di incasso,
--      più IVA 22 % per difetto (come il canone del documento).
--   5) rinnovi.sospensione (già prevista dalla 3n): rinnovo_sospensione (avviso, richiedi, conferma, annulla);
--      _sosp_verifica con i trigger su pagamenti e incassi: al pagamento la sospensione finisce da sola.
--   6) rinnovo_disdetta: una disdetta arrivata fra l'avviso ISTAT e la decorrenza chiude il contratto alla decorrenza.
--   7) portale_apri: canoni adeguati e assistenza sospesa.
--   8) _coperture_doc (scheda del tecnico): assistenza sospesa.
--   Copia delle funzioni sostituite in backup.funzioni_20261216_3p.
-- Niente cambia per documenti, rinnovi, report e avvisi già salvati.
-- Si ferma se mancano le patch 3n o 3o: niente viene modificato.
-- =====================================================================

begin;

-- 0) prerequisiti e copia delle funzioni in uso ---------------------------------------------------------
do $chk$
begin
  if to_regclass('public.rinnovi') is null or to_regprocedure('public._coperture_doc(text, text)') is null then raise exception 'Patch 3p: serve la patch 3n. Niente modificato.'; end if;
  if to_regprocedure('public._team_html(text)') is null or to_regclass('public.team_commenti') is null then raise exception 'Patch 3p: serve la patch 3o. Niente modificato.'; end if;
end $chk$;

create schema if not exists backup;
create table if not exists backup.funzioni_20261216_3p (nome text primary key, definizione text not null, at timestamptz not null default now());
alter table backup.funzioni_20261216_3p enable row level security;
insert into backup.funzioni_20261216_3p (nome, definizione)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p
 where p.oid in ('public._team_cap(jsonb)'::regprocedure, 'public.team_report_salva(jsonb)'::regprocedure,
                 'public._notifica_vede(public.notifiche)'::regprocedure, 'public.rinnovo_disdetta(text, date, date, text)'::regprocedure,
                 'public.portale_apri(text, text, text)'::regprocedure, 'public._coperture_doc(text, text)'::regprocedure)
on conflict (nome) do nothing;

-- 1) attività del report: traduzioni salvate ------------------------------------------------------------------
create or replace function public._team_cap(p jsonb) returns jsonb
language plpgsql set search_path = public as $$
/* (3p) attività: più tag, stato, testo formattato, link con anteprima, allegati, origine del riporto; traduzioni salvate (tr) */
declare o jsonb := '[]'::jsonb; e jsonb; y jsonb; t text; x text; k text; v_id text; m jsonb; ks jsonb; s text; xh text; l jsonb; f jsonb; og jsonb; u uuid := auth.uid(); v_tr jsonb; v_l text; v_y jsonb; v_tt text; v_th text;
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
    -- traduzioni salvate dall'autore (v4.38): it, en, tr, de; titolo e testo formattato ripulito, impronta del testo tradotto
    v_tr := '{}'::jsonb;
    if jsonb_typeof(e -> 'tr') = 'object' then
      for v_l, v_y in select * from jsonb_each(e -> 'tr') loop
        if v_l not in ('it', 'en', 'tr', 'de') or jsonb_typeof(v_y) <> 'object' then continue; end if;
        v_tt := left(btrim(coalesce(v_y ->> 't', '')), 160);
        v_th := case when jsonb_typeof(v_y -> 'xh') = 'string' then public._team_html(v_y ->> 'xh') else '' end;
        if v_tt = '' and v_th = '' then continue; end if;
        v_tr := v_tr || jsonb_build_object(v_l, jsonb_build_object('t', v_tt, 'xh', v_th,
                  'h', case when coalesce(v_y ->> 'h', '') ~ '^[0-9a-z]{1,16}$' then v_y ->> 'h' else '' end,
                  'da', case when coalesce(v_y ->> 'da', '') in ('it', 'en', 'tr', 'de', 'fr', 'es') then v_y ->> 'da' else '' end));
      end loop;
    end if;
    m := case when jsonb_typeof(e -> 'm') = 'array'
           then coalesce((select jsonb_agg(z.v) from (select distinct v from jsonb_array_elements_text(e -> 'm') v where v ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' limit 10) z), '[]'::jsonb)
           else '[]'::jsonb end;
    o := o || jsonb_build_array(jsonb_build_object('id', v_id, 't', t, 'k', k, 'x', x, 'm', m)
      || case when jsonb_array_length(ks) > 0 then jsonb_build_object('ks', ks) else '{}'::jsonb end
      || case when s <> '' then jsonb_build_object('s', s) else '{}'::jsonb end
      || case when xh <> '' then jsonb_build_object('xh', xh) else '{}'::jsonb end
      || case when jsonb_array_length(l) > 0 then jsonb_build_object('l', l) else '{}'::jsonb end
      || case when jsonb_array_length(f) > 0 then jsonb_build_object('f', f) else '{}'::jsonb end
      || case when og is not null then jsonb_build_object('o', og) else '{}'::jsonb end
      || case when v_tr <> '{}'::jsonb then jsonb_build_object('tr', v_tr) else '{}'::jsonb end);
  end loop;
  return o;
end $$;

create or replace function public.team_report_salva(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
/* (3p) attività con tag, stato, testo formattato, link e file; v < 3 non cancella i campi nuovi, v = 3 non cancella le traduzioni */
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
    if v_ver = 3 then v_cap := public._team_tr_unisci(v_cap, old.giorni -> k -> 'cap'); end if;
    if btrim(v_att) <> '' or jsonb_array_length(v_cap) > 0 then
      v_o := v_o || jsonb_build_object(k, (case when btrim(v_att) <> '' then jsonb_build_object('att', v_att) else '{}'::jsonb end)
                                        || (case when jsonb_array_length(v_cap) > 0 then jsonb_build_object('cap', v_cap) else '{}'::jsonb end));
    end if;
  end loop;
  if v_v2 then
    v_modo := coalesce(nullif(p ->> 'modo', ''), 'giorni'); v_sett := public._team_cap(p -> 'attivita');
    if v_ver < 3 then v_sett := public._team_cap_unisci(v_sett, old.attivita); end if;
    if v_ver = 3 then v_sett := public._team_tr_unisci(v_sett, old.attivita); end if;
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

-- 2) avvisi della sospensione ---------------------------------------------------------------------------------
create or replace function public._notifica_vede(n public.notifiche) returns boolean
language sql stable security definer set search_path = public as $$
  /* (3p) */
  select n.autore is distinct from auth.uid() and case
    when n.tipo in ('menzione', 'commento') then coalesce(n.per = auth.uid(), false) and public.is_staff()
    when n.tipo in ('pagamento', 'sepa', 'pagamento_ko') then public.is_team()
    when n.tipo = 'sospensione' then public.is_admin() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
    else public.is_team() or exists (select 1 from public.documenti d where d.id = n.doc_id and d.owner = auth.uid())
         or (n.doc_id is not null and public.is_member(n.doc_id)) end
$$;

-- 3) versione del database per l'app -------------------------------------------------------------------------
create or replace function public.lp_db_versione() returns jsonb
language sql stable set search_path = public as $$
  /* (3p) ultima patch applicata: l'app attiva le funzioni nuove solo quando ci sono */
  select jsonb_build_object('patch', '3p')
$$;

-- una scheda v4.37 (v = 3) manda le attività senza le traduzioni: si tengono quelle già salvate (stesso id)
create or replace function public._team_tr_unisci(p_new jsonb, p_old jsonb) returns jsonb
language sql immutable set search_path = public as $$
  select coalesce(jsonb_agg(case when n.e ? 'tr' then n.e
           else n.e || coalesce((select jsonb_build_object('tr', o.e -> 'tr') from jsonb_array_elements(coalesce(p_old, '[]'::jsonb)) o(e)
                                  where o.e ->> 'id' = n.e ->> 'id' and jsonb_typeof(o.e -> 'tr') = 'object' limit 1), '{}'::jsonb) end order by n.i), '[]'::jsonb)
    from jsonb_array_elements(coalesce(p_new, '[]'::jsonb)) with ordinality n(e, i)
$$;

-- 4) contratto senza scadenza: dati per i controlli ------------------------------------------------------------
create or replace function public._sf_doc(p_doc text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
-- (3p) inizio (con Stripe: inizio dell'abbonamento, come l'app), vincolo, cadenza, preavviso, canone del documento
-- (imponibile, spese di incasso, IVA inclusa). null se il documento non ha righe senza scadenza.
declare d public.documenti; pg public.pagamenti; v_vin int; v_cad int; v_pre int; v_ini date; v_str boolean := false;
begin
  select * into d from public.documenti where id = p_doc;
  if not found or jsonb_typeof(d.payload -> 'abb') is distinct from 'object' or coalesce(d.payload #>> '{pay,mode}', 'classica') = 'noleggio'
     or not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(d.payload -> 'sw') = 'array' then d.payload -> 'sw' else '[]'::jsonb end) x
                    where x ->> 'rinnovo' = 'tacito' and x ->> 'tipo' in ('Abbonamento', 'Annuale')) then return null; end if;
  v_vin := case when coalesce(d.payload #>> '{abb,vincolo}', '') in ('12', '24', '36') then (d.payload #>> '{abb,vincolo}')::int else 12 end;
  v_cad := case when coalesce(d.payload #>> '{abb,cad}', '') in ('1', '2', '3', '12') then (d.payload #>> '{abb,cad}')::int else 1 end;
  v_pre := case when coalesce(d.payload #>> '{abb,preavviso}', '') ~ '^\d{1,3}$' and (d.payload #>> '{abb,preavviso}')::int <= 365 then (d.payload #>> '{abb,preavviso}')::int else 60 end;
  select * into pg from public.pagamenti p where p.doc_id = p_doc and p.piano ->> 'modello' = 'continuo' and p.stato <> 'annullato';
  if found then
    v_str := pg.stripe_sub is not null;
    if coalesce(pg.abbonamento ->> 'inizio', '') ~ '^\d{4}-\d{2}-\d{2}$' then v_ini := (pg.abbonamento ->> 'inizio')::date; end if;
  end if;
  if v_ini is null then begin v_ini := (d.payload #>> '{pay,custom,0,date}')::date; exception when others then v_ini := null; end; end if;
  v_ini := coalesce(v_ini, d.data);
  return jsonb_build_object('inizio', v_ini, 'vincolo', v_vin, 'cad', v_cad, 'preavviso', v_pre, 'vincolo_fine', (v_ini + make_interval(months => v_vin))::date,
    'netto_c', case when coalesce(d.payload #>> '{abb,canNetC}', '') ~ '^\d{1,9}$' then (d.payload #>> '{abb,canNetC}')::bigint end,
    'spese_c', case when coalesce(d.payload #>> '{abb,speseC}', '') ~ '^\d{1,9}$' then (d.payload #>> '{abb,speseC}')::bigint else 0 end,
    'importo_c', case when coalesce(d.payload #>> '{abb,canC}', '') ~ '^\d{1,9}$' then (d.payload #>> '{abb,canC}')::bigint end,
    'stripe', v_str);
end $$;

-- adeguamento ISTAT del canone (a mano) --------------------------------------------------------------------------
create or replace function public.rinnovo_istat(p_doc text, p_dal date, p_perc numeric, p_avviso_il date, p_nota text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
-- (3p) art. 4: dal primo rinnovo, al massimo una volta l'anno, comunicazione scritta almeno 60 giorni prima.
-- La decorrenza cade sempre all'inizio di un periodo di rinnovo. Il canone nuovo lo calcola il database.
declare d public.documenti; s jsonb; r public.rinnovi; chi text := coalesce(auth.jwt() ->> 'email', ''); prev jsonb;
        k int; b date; ok boolean := false; v_ini date; v_vin int; v_cad int; v_net bigint; v_prima bigint; v_sp bigint; v_nn bigint; v_nuovo bigint; v_p100 bigint;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if public.is_tecnico() then raise exception 'operazione non consentita'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = auth.uid() or public.is_team()) then raise exception 'documento non accessibile'; end if;
  if not (public.is_admin() or d.owner = auth.uid()) then raise exception 'l''adeguamento lo registrano gli amministratori o l''autore del documento'; end if;
  if d.status <> 'firmato' then raise exception 'documento non firmato'; end if;
  s := public._sf_doc(p_doc);
  if s is null then raise exception 'il documento non ha righe senza scadenza'; end if;
  if p_perc is null or p_perc = 0 or p_perc < -20 or p_perc > 20 or round(p_perc, 2) <> p_perc then raise exception 'variazione non valida: da -20 a +20 %%, al massimo due decimali, diversa da zero'; end if;
  if p_avviso_il is null or p_avviso_il > current_date + 1 or p_avviso_il < current_date - 400 then raise exception 'data dell''avviso al cliente non valida'; end if;
  if p_dal is null or p_dal < p_avviso_il + 60 then raise exception 'la decorrenza deve cadere almeno 60 giorni dopo l''avviso al cliente (art. 4)'; end if;
  if p_dal < (s ->> 'vincolo_fine')::date then raise exception 'l''adeguamento vale dal primo rinnovo, dopo il vincolo (dal %)', to_char((s ->> 'vincolo_fine')::date, 'DD/MM/YYYY'); end if;
  if p_dal > current_date + 800 then raise exception 'decorrenza troppo lontana'; end if;
  if length(coalesce(p_nota, '')) > 300 then raise exception 'nota troppo lunga (max 300)'; end if;
  v_ini := (s ->> 'inizio')::date; v_vin := (s ->> 'vincolo')::int; v_cad := (s ->> 'cad')::int;
  for k in 0..600 loop
    b := (v_ini + make_interval(months => v_vin + k * v_cad))::date;
    if b = p_dal then ok := true; exit; end if;
    if b > p_dal then exit; end if;
  end loop;
  if not ok then raise exception 'la decorrenza deve coincidere con l''inizio di un periodo di rinnovo'; end if;
  select * into r from public.rinnovi where doc_id = p_doc for update;
  if found and r.fine is not null and r.fine <= p_dal then raise exception 'il contratto termina prima della decorrenza (disdetta registrata)'; end if;
  select e into prev from jsonb_array_elements(coalesce(r.canoni, '[]'::jsonb)) e order by (e ->> 'dal')::date desc limit 1;
  if prev is not null then
    if p_dal <= (prev ->> 'dal')::date then raise exception 'c''è già un adeguamento con decorrenza uguale o successiva'; end if;
    if p_dal < ((prev ->> 'dal')::date + interval '12 months')::date then
      raise exception 'al massimo un adeguamento l''anno (art. 4): il prossimo può partire dal %', to_char(((prev ->> 'dal')::date + interval '12 months')::date, 'DD/MM/YYYY'); end if;
    v_net := (prev ->> 'netto_c')::bigint; v_prima := (prev ->> 'importo_c')::bigint;
  else
    v_net := (s ->> 'netto_c')::bigint; v_prima := (s ->> 'importo_c')::bigint;
  end if;
  if v_net is null or v_net <= 0 then raise exception 'canone del documento non trovato'; end if;
  v_sp := coalesce((s ->> 'spese_c')::bigint, 0);
  v_p100 := round(p_perc * 100);
  v_nn := round((v_net * (10000 + v_p100))::numeric / 10000);
  v_nuovo := ((v_nn + v_sp) * 122) / 100;
  insert into public.rinnovi (doc_id) values (p_doc) on conflict (doc_id) do nothing;
  update public.rinnovi
     set canoni = coalesce(canoni, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('dal', p_dal, 'perc', p_perc, 'netto_c', v_nn, 'spese_c', v_sp,
                    'importo_c', v_nuovo, 'prima_c', v_prima, 'avviso_il', p_avviso_il, 'nota', nullif(trim(coalesce(p_nota, '')), ''), 'da', chi, 'at', now())),
         eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'istat', 'dal', p_dal, 'perc', p_perc, 'importo_c', v_nuovo, 'da', chi)) || coalesce(eventi, '[]'::jsonb), '$[0 to 99]'),
         updated_at = now()
   where doc_id = p_doc returning * into r;
  perform public._doc_event(p_doc, 'abbonamento_istat', '', '', chi, jsonb_build_object('dal', p_dal, 'perc', p_perc, 'importo_c', v_nuovo, 'prima_c', v_prima, 'avviso_il', p_avviso_il));
  return to_jsonb(r);
end $$;

create or replace function public.rinnovo_istat_annulla(p_doc text, p_dal date, p_motivo text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
-- (3p) toglie l'ultimo adeguamento, solo se non è ancora in vigore. Amministratori o autore.
declare d public.documenti; r public.rinnovi; chi text := coalesce(auth.jwt() ->> 'email', ''); ult jsonb;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if public.is_tecnico() then raise exception 'operazione non consentita'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (public.is_admin() or d.owner = auth.uid()) then raise exception 'l''adeguamento lo annullano gli amministratori o l''autore del documento'; end if;
  if length(coalesce(p_motivo, '')) > 300 then raise exception 'motivo troppo lungo (max 300)'; end if;
  select * into r from public.rinnovi where doc_id = p_doc for update;
  select e into ult from jsonb_array_elements(coalesce(r.canoni, '[]'::jsonb)) e order by (e ->> 'dal')::date desc limit 1;
  if ult is null or (ult ->> 'dal')::date is distinct from p_dal then raise exception 'si annulla solo l''ultimo adeguamento registrato'; end if;
  if p_dal <= current_date then raise exception 'adeguamento già in vigore: non si annulla'; end if;
  update public.rinnovi
     set canoni = coalesce((select jsonb_agg(e order by e ->> 'dal') from jsonb_array_elements(canoni) e where (e ->> 'dal')::date <> p_dal), '[]'::jsonb),
         eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'istat_annullato', 'dal', p_dal, 'motivo', nullif(trim(coalesce(p_motivo, '')), ''), 'da', chi)) || coalesce(eventi, '[]'::jsonb), '$[0 to 99]'),
         updated_at = now()
   where doc_id = p_doc returning * into r;
  perform public._doc_event(p_doc, 'abbonamento_istat_annullato', '', '', chi, jsonb_build_object('dal', p_dal, 'motivo', nullif(trim(coalesce(p_motivo, '')), '')));
  return to_jsonb(r);
end $$;

-- 5) sospensione dell'assistenza dopo un canone non pagato ---------------------------------------------------------
-- sospensione = {stato: avviso | richiesta | attiva | ripresa | chiusa | annullata, quota (scadenza del canone non pagato),
--   importo_c, pagati_min (Stripe: canoni pagati che servono) o copre_c (altri metodi: incassato che serve), avviso_il, canale,
--   avviso_da, conferme {autore, admin}, dal (inizio della sospensione), ripresa_il, annullata_il, annullata_da, motivo}
create or replace function public.rinnovo_sospensione(p_doc text, p_azione text, p jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
-- (3p) mai automatica: avviso al cliente, almeno 7 giorni, conferma dell'autore del documento E di un amministratore
-- (se l'autore è amministratore basta lui). Riprende da sola al pagamento (_sosp_verifica). Su Stripe non cambia nulla.
declare d public.documenti; s jsonb; r public.rinnovi; o jsonb; chi text := coalesce(auth.jwt() ->> 'email', ''); io uuid := auth.uid();
        adm boolean; aut boolean; pg public.pagamenti; v_inc bigint; v_q date; v_il date; v_min int; v_cop bigint; v_can text; v_avv text := ''; v_c jsonb;
begin
  if io is null then raise exception 'non autenticato'; end if;
  if public.is_tecnico() then raise exception 'operazione non consentita'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = io or public.is_team()) then raise exception 'documento non accessibile'; end if;
  adm := public.is_admin(); aut := d.owner = io;
  if not (adm or aut) then raise exception 'la sospensione la gestiscono l''autore del documento e gli amministratori'; end if;
  s := public._sf_doc(p_doc);
  if s is null or d.status <> 'firmato' then raise exception 'solo per i contratti senza scadenza firmati'; end if;
  select * into r from public.rinnovi where doc_id = p_doc for update;
  o := case when found then r.sospensione end;
  p := coalesce(p, '{}'::jsonb);
  if p_azione = 'avviso' then
    if o is not null and o ->> 'stato' in ('avviso', 'richiesta', 'attiva') then raise exception 'c''è già una sospensione in corso'; end if;
    begin v_q := (p ->> 'quota')::date; exception when others then v_q := null; end;
    if v_q is null or v_q > current_date - 30 then raise exception 'la sospensione si propone 30 giorni dopo la scadenza del canone non pagato'; end if;
    begin v_il := coalesce(nullif(p ->> 'il', '')::date, current_date); exception when others then v_il := null; end;
    if v_il is null or v_il > current_date + 1 or v_il < current_date - 60 then raise exception 'data dell''avviso non valida'; end if;
    v_can := coalesce(p ->> 'canale', '');
    if v_can not in ('pec', 'email', 'raccomandata', 'altro') then raise exception 'canale dell''avviso non valido'; end if;
    select * into pg from public.pagamenti x where x.doc_id = p_doc and x.piano ->> 'modello' = 'continuo' and x.stato <> 'annullato' and x.stripe_sub is not null;
    if found then
      if coalesce(pg.abbonamento ->> 'stato', '') <> 'insoluto' then raise exception 'su Stripe il canone non risulta insoluto'; end if;
      v_min := coalesce((pg.abbonamento ->> 'pagati')::int, 0) + 1;
    else
      begin v_cop := (p ->> 'copre_c')::bigint; exception when others then v_cop := null; end;
      select coalesce(i.incassato_c, 0) into v_inc from public.incassi i where i.doc_id = p_doc;
      if v_cop is null or v_cop <= 0 or v_cop > 100000000 then raise exception 'importo del canone non pagato non valido'; end if;
      if v_cop <= coalesce(v_inc, 0) then raise exception 'il canone risulta già pagato'; end if;
    end if;
    o := jsonb_build_object('stato', 'avviso', 'quota', v_q, 'importo_c', case when coalesce(p ->> 'importo_c', '') ~ '^\d{1,9}$' then (p ->> 'importo_c')::bigint end,
           'pagati_min', v_min, 'copre_c', v_cop, 'avviso_il', v_il, 'canale', v_can, 'avviso_da', chi, 'conferme', '{}'::jsonb);
  elsif p_azione in ('richiedi', 'conferma') then
    if p_azione = 'richiedi' and (o is null or o ->> 'stato' <> 'avviso') then raise exception 'prima registra l''avviso al cliente'; end if;
    if p_azione = 'conferma' and (o is null or o ->> 'stato' <> 'richiesta') then raise exception 'nessuna richiesta di sospensione da confermare'; end if;
    if current_date < (o ->> 'avviso_il')::date + 7 then raise exception 'la sospensione si conferma almeno 7 giorni dopo l''avviso: dal %', to_char((o ->> 'avviso_il')::date + 7, 'DD/MM/YYYY'); end if;
    v_c := coalesce(o -> 'conferme', '{}'::jsonb);
    if p_azione = 'conferma' and not ((aut and not (v_c ? 'autore')) or (adm and not (v_c ? 'admin'))) then
      raise exception '%', case when not (v_c ? 'autore') then 'serve la conferma dell''autore del documento' else 'serve la conferma di un amministratore' end; end if;
    if aut and not (v_c ? 'autore') then v_c := v_c || jsonb_build_object('autore', jsonb_build_object('da', chi, 'at', now())); end if;
    if adm and not (v_c ? 'admin') then v_c := v_c || jsonb_build_object('admin', jsonb_build_object('da', chi, 'at', now())); end if;
    o := o || jsonb_build_object('conferme', v_c);
    if v_c ? 'autore' and v_c ? 'admin' then o := o || jsonb_build_object('stato', 'attiva', 'dal', current_date); v_avv := 'Assistenza sospesa';
    else o := o || jsonb_build_object('stato', 'richiesta'); v_avv := case when v_c ? 'autore' then 'Sospensione da confermare: serve un amministratore' else 'Sospensione da confermare: serve l''autore del documento' end; end if;
  elsif p_azione = 'annulla' then
    if o is null or o ->> 'stato' not in ('avviso', 'richiesta', 'attiva') then raise exception 'nessuna sospensione da annullare'; end if;
    if o ->> 'stato' = 'attiva' and not adm then raise exception 'una sospensione attiva la toglie un amministratore'; end if;
    if length(coalesce(p ->> 'motivo', '')) > 300 then raise exception 'motivo troppo lungo (max 300)'; end if;
    o := o || jsonb_build_object('stato', 'annullata', 'annullata_il', now(), 'annullata_da', chi, 'motivo', nullif(trim(coalesce(p ->> 'motivo', '')), ''));
    if r.sospensione ->> 'stato' = 'attiva' then v_avv := 'Assistenza ripresa'; end if;
  else
    raise exception 'azione non valida';
  end if;
  insert into public.rinnovi (doc_id) values (p_doc) on conflict (doc_id) do nothing;
  update public.rinnovi
     set sospensione = o,
         eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'sospensione_' || p_azione, 'stato', o ->> 'stato', 'da', chi)) || coalesce(eventi, '[]'::jsonb), '$[0 to 99]'),
         updated_at = now()
   where doc_id = p_doc returning * into r;
  perform public._doc_event(p_doc, 'assistenza_sospensione_' || p_azione, '', '', chi, jsonb_build_object('stato', o ->> 'stato', 'quota', o ->> 'quota'));
  if v_avv <> '' then perform public._notifica('sospensione', p_doc, null, (o ->> 'importo_c')::bigint, v_avv, '', 'sosp-' || p_doc || '-' || p_azione || '-' || floor(extract(epoch from clock_timestamp()) * 1000)::bigint); end if;
  return to_jsonb(r);
end $$;

-- al pagamento la sospensione finisce da sola (anche una proposta o una richiesta ancora aperta)
create or replace function public._sosp_verifica(p_doc text) returns void
language plpgsql security definer set search_path = public as $$
-- (3p) Stripe: canoni pagati ≥ pagati_min; altri metodi: incassato ≥ copre_c. Mai bloccare il pagamento.
declare r public.rinnovi; o jsonb; v int; c bigint; pagato boolean := false; nuovo text;
begin
  select * into r from public.rinnovi where doc_id = p_doc;
  if not found then return; end if;
  o := r.sospensione;
  if o is null or coalesce(o ->> 'stato', '') not in ('avviso', 'richiesta', 'attiva') then return; end if;
  if o ->> 'pagati_min' is not null then
    select coalesce((x.abbonamento ->> 'pagati')::int, 0) into v from public.pagamenti x where x.doc_id = p_doc;
    pagato := coalesce(v, 0) >= (o ->> 'pagati_min')::int;
  elsif o ->> 'copre_c' is not null then
    select i.incassato_c into c from public.incassi i where i.doc_id = p_doc;
    pagato := coalesce(c, 0) >= (o ->> 'copre_c')::bigint;
  end if;
  if not pagato then return; end if;
  nuovo := case when o ->> 'stato' = 'attiva' then 'ripresa' else 'chiusa' end;
  update public.rinnovi
     set sospensione = o || jsonb_build_object('stato', nuovo, 'ripresa_il', now()),
         eventi = jsonb_path_query_array(jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'sospensione_' || nuovo, 'motivo', 'canone pagato')) || coalesce(eventi, '[]'::jsonb), '$[0 to 99]'),
         updated_at = now()
   where doc_id = p_doc;
  if nuovo = 'ripresa' then perform public._notifica('sospensione', p_doc, null, (o ->> 'importo_c')::bigint, 'Assistenza ripresa: canone pagato', '', 'sosp-' || p_doc || '-ripresa-' || floor(extract(epoch from clock_timestamp()) * 1000)::bigint); end if;
exception when others then
  raise warning 'verifica della sospensione non riuscita (%): %', p_doc, sqlerrm;
end $$;
create or replace function public.sosp_verifica_tr() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public._sosp_verifica(new.doc_id);
  return new;
end $$;
drop trigger if exists sosp_pagamenti on public.pagamenti;
create trigger sosp_pagamenti after update of abbonamento on public.pagamenti for each row
  when (new.abbonamento is distinct from old.abbonamento) execute function public.sosp_verifica_tr();
drop trigger if exists sosp_incassi on public.incassi;
create trigger sosp_incassi after insert or update of incassato_c on public.incassi for each row execute function public.sosp_verifica_tr();


-- 6) disdetta dopo l'avviso ISTAT --------------------------------------------------------------------------------
create or replace function public.rinnovo_disdetta(p_doc text, p_richiesta date, p_fine date, p_nota text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
-- v4.36 (3n) · v4.38 (3p): chi disdice dopo l'avviso di un adeguamento ISTAT esce alla decorrenza (art. 4), senza preavviso
declare d public.documenti; r public.rinnovi; chi text := coalesce(auth.jwt() ->> 'email', '');
        v_vin int; v_pre int; v_inizio date; v_vfine date; v_istat date;
begin
  if auth.uid() is null then raise exception 'non autenticato'; end if;
  if public.is_tecnico() then raise exception 'operazione non consentita'; end if;
  select * into d from public.documenti where id = p_doc;
  if not found or not (d.owner = auth.uid() or public.is_team()) then raise exception 'documento non accessibile'; end if;
  if not (public.is_admin() or d.owner = auth.uid()) then
    raise exception 'la disdetta la registrano gli amministratori o l''autore del documento'; end if;
  if not (d.status = 'firmato' or (d.tipo = 'pagamento' and d.status = 'inviato')) then raise exception 'documento non firmato'; end if;
  if jsonb_typeof(d.payload -> 'abb') is distinct from 'object'
     or coalesce(d.payload -> 'pay' ->> 'mode', 'classica') = 'noleggio'
     or not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(d.payload -> 'sw') = 'array' then d.payload -> 'sw' else '[]'::jsonb end) x
                    where x ->> 'rinnovo' = 'tacito' and x ->> 'tipo' in ('Abbonamento', 'Annuale')) then
    raise exception 'il documento non ha righe senza scadenza'; end if;
  if p_richiesta is null or p_richiesta > current_date + 1 or p_richiesta < current_date - 400 then raise exception 'data della disdetta non valida'; end if;
  if length(coalesce(p_nota, '')) > 300 then raise exception 'nota troppo lunga (max 300)'; end if;
  v_vin := coalesce((d.payload -> 'abb' ->> 'vincolo')::int, 12);
  v_pre := coalesce((d.payload -> 'abb' ->> 'preavviso')::int, 60);
  begin v_inizio := (d.payload -> 'pay' -> 'custom' -> 0 ->> 'date')::date; exception when others then v_inizio := null; end;
  v_inizio := coalesce(v_inizio, d.data);
  v_vfine := (v_inizio + make_interval(months => v_vin))::date;
  -- la fine la calcola l'app (con Stripe la ricalcola lp-pagamenti dall'ancora): qui i limiti
  -- (fine: al più un periodo annuale dopo il più tardi fra vincolo e preavviso, con un margine per l'avvio su Stripe)
  select min((e ->> 'dal')::date) into v_istat from public.rinnovi n, jsonb_array_elements(coalesce(n.canoni, '[]'::jsonb)) e
   where n.doc_id = p_doc and (e ->> 'avviso_il')::date <= p_richiesta and p_richiesta <= (e ->> 'dal')::date;
  if p_fine is null or p_fine < v_vfine or (p_fine < p_richiesta + v_pre and p_fine is distinct from v_istat)
     or p_fine > greatest(v_vfine, p_richiesta + v_pre) + 430 then
    raise exception 'data di fine non coerente con vincolo e preavviso'; end if;
  select * into r from public.rinnovi where doc_id = p_doc;
  if found and r.fine is not null and not public.is_admin() then
    raise exception 'disdetta già registrata: la cambia un amministratore'; end if;
  insert into public.rinnovi (doc_id, disdetta_il, fine, nota, registrata_da, registrata_at, stripe, eventi)
  values (p_doc, p_richiesta, p_fine, nullif(trim(coalesce(p_nota, '')), ''), chi, now(), null,
          jsonb_build_array(jsonb_build_object('at', now(), 'tipo', 'disdetta', 'il', p_richiesta, 'fine', p_fine, 'da', chi)))
  on conflict (doc_id) do update
    set disdetta_il = excluded.disdetta_il, fine = excluded.fine, nota = excluded.nota, registrata_da = excluded.registrata_da,
        registrata_at = excluded.registrata_at, stripe = null, updated_at = now(),
        eventi = jsonb_path_query_array(excluded.eventi || rinnovi.eventi, '$[0 to 99]')
  returning * into r;
  perform public._doc_event(p_doc, 'abbonamento_disdetta', '', '', chi,
    jsonb_build_object('il', p_richiesta, 'fine', p_fine, 'nota', nullif(trim(coalesce(p_nota, '')), '')));
  return to_jsonb(r);
end $$;

-- 7) Area Cliente: canoni adeguati e sospensione -------------------------------------------------------------------
create or replace function public.portale_apri(p_token text, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
-- v4.36 (3n): anche le disdette dei contratti senza scadenza (solo data di fine)
-- v4.38 (3p): canoni adeguati (ISTAT) e assistenza sospesa per un canone non pagato
declare l public.portale_link; c public.clienti; ids text[]; ultimo timestamptz;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into l from public.portale_link where token = p_token;
  if not found or not l.attivo then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  select * into c from public.clienti where id = l.cliente_id;
  if not found or c.active is false then return jsonb_build_object('error', 'LINK_NON_VALIDO'); end if;
  -- l'ambito segue la scheda anche se nel frattempo è cambiata (link creato prima)
  select coalesce(array_agg(x), '{}') into ids from public.portale_doc_ids(l.cliente_id, public.portale_partner_di(l.cliente_id)) x;
  -- un'apertura ogni 10 minuti per dispositivo nel registro (i ricaricamenti non contano)
  select max(at) into ultimo from public.portale_eventi
   where cliente_id = l.cliente_id and azione = 'aperto' and ua = left(coalesce(p_ua, ''), 300) and at > now() - interval '10 minutes';
  if ultimo is null then
    update public.portale_link set aperture = aperture + 1, ultimo_accesso = now() where cliente_id = l.cliente_id;
    perform public._portale_log(l.cliente_id, 'aperto', jsonb_build_object('documenti', coalesce(array_length(ids, 1), 0)), 'cliente', p_ip, p_ua);
  else
    update public.portale_link set ultimo_accesso = now() where cliente_id = l.cliente_id;
  end if;
  return jsonb_build_object(
    'cliente', jsonb_build_object('ragione', c.ragione, 'piva', c.piva, 'cod_fisc', c.cod_fisc, 'citta', c.citta, 'prov', c.prov),
    'partner', l.partner_id is not null,
    'documenti', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'tipo', d.tipo, 'status', d.status, 'numero', d.numero, 'data', d.data,
        'cliente', d.cliente, 'importo', d.importo, 'pay_mode', d.pay_mode, 'plan', d.plan, 'signed', d.signed, 'hash', d.hash, 'hash_ver', d.hash_ver,
        'created_at', d.created_at, 'updated_at', d.updated_at, 'payload', d.payload) order by d.data desc nulls last, d.numero desc)
        from public.documenti d where d.id = any(ids)), '[]'::jsonb),
    'pagamenti', coalesce((select jsonb_agg(to_jsonb(p) - array['sessione', 'sessione_url', 'sessione_scade', 'stripe_customer', 'stripe_pi', 'stripe_sub', 'creato_da'])
        from public.pagamenti p where p.doc_id = any(ids)), '[]'::jsonb),
    'quote', coalesce((select jsonb_agg(to_jsonb(q) - array['sessione', 'sessione_url', 'sessione_scade', 'stripe_customer', 'stripe_pi', 'creato_da'])
        from public.pagamenti_quote q where q.doc_id = any(ids)), '[]'::jsonb),
    'incassi', coalesce((select jsonb_agg(jsonb_build_object('doc_id', i.doc_id, 'scadenza', i.scadenza, 'stato', i.stato,
        'incassato_c', i.incassato_c, 'incassato_il', i.incassato_il, 'estremi', i.estremi))
        from public.incassi i where i.doc_id = any(ids)), '[]'::jsonb),
    'fatture', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'doc_id', f.doc_id, 'numero', f.numero, 'data', f.data, 'scadenza', f.scadenza,
        'importo_c', f.importo_c, 'stato', f.stato, 'fonte', f.fonte) order by f.data desc nulls last)
        from public.fatture f where f.doc_id = any(ids) and f.stato <> 'annullata'), '[]'::jsonb),
    'assistenza', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'sezione', x.sezione, 'titolo', x.titolo, 'testo', x.testo, 'url', x.url,
        'tipo', x.tipo, 'valore', x.valore) order by x.sezione, x.ordine, x.titolo)
        from public.portale_contenuti x where x.attivo), '[]'::jsonb),
    -- v4.31: coperture di assistenza registrate a mano nella scheda. Al cliente vanno solo pacchetto e date:
    -- niente note interne né chi le ha registrate.
    'coperture', coalesce((select jsonb_agg(jsonb_build_object('pacchetto', a ->> 'pacchetto', 'dal', a ->> 'dal', 'al', a ->> 'al'))
        from jsonb_array_elements(case when jsonb_typeof(c.assistenza) = 'array' then c.assistenza else '[]'::jsonb end) a
        where jsonb_typeof(a) = 'object' and coalesce(a ->> 'al', '') ~ '^\d{4}-\d{2}-\d{2}$'), '[]'::jsonb),
    -- v4.36: contratti senza scadenza disdetti: al cliente solo la data di fine (niente note né autore)
    -- v4.38: canoni adeguati (decorrenza e importo) e sospensione in corso (data e canone non pagato)
    'rinnovi', coalesce((select jsonb_agg(jsonb_build_object('doc_id', r.doc_id, 'fine', r.fine,
          'canoni', coalesce((select jsonb_agg(jsonb_build_object('dal', e ->> 'dal', 'importo_c', (e ->> 'importo_c')::bigint, 'perc', (e ->> 'perc')::numeric) order by e ->> 'dal')
                              from jsonb_array_elements(coalesce(r.canoni, '[]'::jsonb)) e), '[]'::jsonb),
          'sospensione', case when r.sospensione ->> 'stato' = 'attiva' then jsonb_build_object('stato', 'attiva', 'dal', r.sospensione ->> 'dal', 'quota', r.sospensione ->> 'quota') end))
        from public.rinnovi r where r.doc_id = any(ids)
         and (r.fine is not null or jsonb_array_length(coalesce(r.canoni, '[]'::jsonb)) > 0 or r.sospensione ->> 'stato' = 'attiva')), '[]'::jsonb));
end $$;

-- 8) scheda del tecnico: assistenza sospesa ------------------------------------------------------------------------
create or replace function public._coperture_doc(p_ragione text, p_piva text) returns jsonb
language sql stable set search_path = public as $$
  -- v4.36 (3n): coperture di assistenza dei contratti firmati di un cliente, come coperture() dell'app: stesso cliente
  -- (P.IVA, oppure ragione sociale se manca), righe Update & Supporto non opzionali, dalla firma per i mesi della riga
  -- (vuoti: durata del noleggio o 12); righe senza scadenza fino alla disdetta (9999-12-31 = fino a disdetta).
  -- v4.38 (3p): «sospesa» se l'assistenza del contratto è sospesa per un canone non pagato (il tecnico lo vede prima di andare).
  with docs as (
    select d.id, d.payload p,
           left(coalesce(d.payload #>> '{sign,acc,tsIso}', d.payload #>> '{sign,vess,tsIso}', d.payload #>> '{sign,mand,tsIso}',
                         d.payload #>> '{meta,signedCopy,dataFirma}', d.payload #>> '{meta,signedCopy,ts}', d.payload #>> '{head,data}', d.data::text, ''), 10) as dal
      from public.documenti d
     where d.status = 'firmato' and coalesce(d.tipo, 'ordine') <> 'pagamento'
       and case when upper(regexp_replace(coalesce(p_piva, ''), '[^A-Za-z0-9]', '', 'g')) <> ''
                 and upper(regexp_replace(coalesce(d.payload #>> '{cli,piva}', ''), '[^A-Za-z0-9]', '', 'g')) <> ''
                then upper(regexp_replace(p_piva, '[^A-Za-z0-9]', '', 'g')) = upper(regexp_replace(d.payload #>> '{cli,piva}', '[^A-Za-z0-9]', '', 'g'))
                else trim(coalesce(p_ragione, '')) <> ''
                 and lower(trim(coalesce(nullif(trim(d.payload #>> '{cli,ragione}'), ''), d.cliente, ''))) = lower(trim(p_ragione)) end
  ), righe as (
    select x.id, x.p, x.dal, r.v
      from docs x, jsonb_array_elements(case when jsonb_typeof(x.p -> 'sw') = 'array' then x.p -> 'sw' else '[]'::jsonb end) r(v)
     where x.dal ~ '^\d{4}-\d{2}-\d{2}$' and jsonb_typeof(r.v) = 'object' and trim(coalesce(r.v ->> 'nome', '')) <> ''
       and case when coalesce(r.v ->> 'cat', '') <> '' then r.v ->> 'cat' = 'update' else (r.v ->> 'nome') ~* '(update|support|assistenz|manutenz)' end
       and not (lower(coalesce(x.p #>> '{opz,on}', '')) = 'true' and coalesce(r.v ->> 'opz', '') in ('agg', 'dec'))
  )
  select coalesce(jsonb_agg(jsonb_build_object('pacchetto', trim(v ->> 'nome'), 'dal', dal,
           'sospesa', exists (select 1 from public.rinnovi n where n.doc_id = righe.id and n.sospensione ->> 'stato' = 'attiva'),
           'al', case when v ->> 'rinnovo' = 'tacito' and v ->> 'tipo' in ('Abbonamento', 'Annuale') and jsonb_typeof(p -> 'abb') = 'object'
                           and coalesce(p #>> '{pay,mode}', 'classica') <> 'noleggio'
                      then coalesce((select (n.fine - 1)::text from public.rinnovi n where n.doc_id = righe.id and n.fine is not null), '9999-12-31')
                      else ((dal::date + make_interval(months => case
                              when coalesce(v ->> 'mesi', '') ~ '^[1-9][0-9]{0,2}$' then (v ->> 'mesi')::int
                              when coalesce(p #>> '{pay,mode}', '') = 'noleggio' and coalesce(p #>> '{pay,nol,mesi}', '') ~ '^[1-9][0-9]{0,2}$' then (p #>> '{pay,nol,mesi}')::int
                              else 12 end))::date - 1)::text end)), '[]'::jsonb)
    from righe
$$;

-- permessi ------------------------------------------------------------------------------------------------------
revoke all on function public._team_cap(jsonb) from public, anon, authenticated;
revoke all on function public._team_tr_unisci(jsonb, jsonb) from public, anon, authenticated;
revoke all on function public._sf_doc(text) from public, anon, authenticated;
revoke all on function public._sosp_verifica(text) from public, anon, authenticated;
revoke all on function public.sosp_verifica_tr() from public, anon, authenticated;
revoke all on function public.lp_db_versione() from public, anon;
grant execute on function public.lp_db_versione() to authenticated;
revoke all on function public.rinnovo_istat(text, date, numeric, date, text) from public, anon;
grant execute on function public.rinnovo_istat(text, date, numeric, date, text) to authenticated;
revoke all on function public.rinnovo_istat_annulla(text, date, text) from public, anon;
grant execute on function public.rinnovo_istat_annulla(text, date, text) to authenticated;
revoke all on function public.rinnovo_sospensione(text, text, jsonb) from public, anon;
grant execute on function public.rinnovo_sospensione(text, text, jsonb) to authenticated;

-- verifica: tutte le colonne devono essere true ----------------------------------------------------------------------
select
  (select count(*) from backup.funzioni_20261216_3p) = 6                                                                          as copia_6_funzioni,
  pg_get_functiondef('public._team_cap(jsonb)'::regprocedure) like '%(3p)%'                                                        as attivita_traduzioni,
  pg_get_functiondef('public.team_report_salva(jsonb)'::regprocedure) like '%_team_tr_unisci%'                                    as report_v3_tiene_traduzioni,
  pg_get_functiondef('public._notifica_vede(public.notifiche)'::regprocedure) like '%(3p)%'                                        as avvisi_3p,
  pg_get_functiondef('public.rinnovo_disdetta(text, date, date, text)'::regprocedure) like '%v_istat%'                             as disdetta_istat,
  pg_get_functiondef('public.portale_apri(text, text, text)'::regprocedure) like '%sospensione%'                                   as portale_3p,
  pg_get_functiondef('public._coperture_doc(text, text)'::regprocedure) like '%sospesa%'                                           as tecnico_3p,
  has_function_privilege('authenticated', 'public.rinnovo_istat(text, date, numeric, date, text)', 'execute')
    and has_function_privilege('authenticated', 'public.rinnovo_sospensione(text, text, jsonb)', 'execute')
    and not has_function_privilege('anon', 'public.rinnovo_istat(text, date, numeric, date, text)', 'execute')
    and not has_function_privilege('anon', 'public.rinnovo_sospensione(text, text, jsonb)', 'execute')                            as permessi_rpc,
  not has_function_privilege('authenticated', 'public._sosp_verifica(text)', 'execute')
    and not has_function_privilege('authenticated', 'public._sf_doc(text)', 'execute')                                             as funzioni_interne,
  (select count(*) from pg_trigger where tgname in ('sosp_pagamenti', 'sosp_incassi') and not tgisinternal) = 2                    as trigger_ripresa,
  (select (public.lp_db_versione() ->> 'patch')) = '3p'                                                                            as versione;

commit;
