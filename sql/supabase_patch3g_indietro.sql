-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3g (portale cliente)
-- Toglie funzioni e tabelle del portale: i link inviati smettono di funzionare e lo storico del portale
-- e i contenuti dell'Assistenza vengono cancellati. Documenti, pagamenti, incassi e fatture non cambiano.
-- Prima pubblicare di nuovo l'app senza il portale (revert della PR) e togliere la funzione lp-portale.
-- =====================================================================
drop function if exists public.portale_copia(text, text, text, text);
drop function if exists public.portale_evento(text, text, jsonb, text, text);
drop function if exists public.portale_apri(text, text, text);
drop function if exists public.portale_contenuto_elimina(uuid);
drop function if exists public.portale_contenuto_salva(jsonb);
drop function if exists public.portale_contenuti_lista();
drop function if exists public.portale_storico(text, int);
drop function if exists public.portale_link_attivi();
drop function if exists public.portale_link_inviato(text, text, text);
drop function if exists public.portale_link_disattiva(text);
drop function if exists public.portale_link_crea(text, boolean);
drop function if exists public.portale_link_info(text);
drop function if exists public._portale_log(text, text, jsonb, text, text, text);
drop function if exists public.portale_doc_ids(text, text);
drop function if exists public.portale_partner_di(text);
drop function if exists public.portale_puo(text);
drop function if exists public.portale_norm_fisc(text);
drop table if exists public.portale_eventi;
drop table if exists public.portale_link;
drop table if exists public.portale_contenuti;
select 'patch 3g tolta' as esito;
