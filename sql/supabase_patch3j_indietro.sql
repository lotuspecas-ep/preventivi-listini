-- =====================================================================
-- Copia Commissioni · ritorno indietro della patch 3j
-- Riporta portale_apri alla versione della patch 3g (senza le coperture registrate a mano).
-- L'Area Cliente continua a mostrare lo stato dell'assistenza calcolato dai soli ordini firmati.
-- =====================================================================

create or replace function public.portale_apri(p_token text, p_ip text default '', p_ua text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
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
        from public.portale_contenuti x where x.attivo), '[]'::jsonb));
end $$;

select 'patch 3j tolta' as esito;
