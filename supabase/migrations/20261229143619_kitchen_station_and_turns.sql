SET LOCAL lock_timeout='4s';
CREATE FUNCTION private.patched(p_def text, p_from text, p_to text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  IF (length(p_def)-length(replace(p_def,p_from,'')))/length(p_from)<>1 THEN RAISE EXCEPTION 'No se pudo ajustar: %',left(p_from,80); END IF;
  RETURN replace(p_def,p_from,p_to); END $$;
-- Comanda de cocina: la categoría cero significa "todo el pedido", incluso lo escrito a mano.
DO $q$ BEGIN
  EXECUTE private.patched(pg_get_functiondef('public.pos_station_queue'::regproc),
    'AND (oi.product_id IN (SELECT id FROM station_products)',
    $a$AND ('00000000-0000-0000-0000-000000000000'::uuid = ANY(p_category_ids)
           OR oi.product_id IN (SELECT id FROM station_products)$a$);
END $q$;
-- Ventas por turno: mismas cuentas de siempre, limitadas a una caja.
DO $r$ DECLARE d text; t text; BEGIN
  d:=pg_get_functiondef('public.pos_sales_report'::regproc);
  EXECUTE private.patched(d,$a$    'generated_at', now()$a$,$a$    'turns', (SELECT coalesce(jsonb_agg(jsonb_build_object('id',cs.id,'shift',cs.shift,'opened_at',cs.opened_at,'closed_at',cs.closed_at,'opened_by',p.username,'closed_by',q.username,
         'tickets',(SELECT count(*) FROM public.tickets t WHERE t.cash_session_id=cs.id AND t.status='PAID'),
         'total_cents',(SELECT coalesce(sum(t.total_cents),0) FROM public.tickets t WHERE t.cash_session_id=cs.id AND t.status='PAID')) ORDER BY cs.opened_at),'[]'::jsonb)
       FROM public.cash_sessions cs LEFT JOIN public.profiles p ON p.id=cs.opened_by LEFT JOIN public.profiles q ON q.id=cs.closed_by
       WHERE p_from=p_to AND cs.location_id=p_location_id AND cs.opened_at<v_end AND coalesce(cs.closed_at,now())>=v_start),
    'generated_at', now()$a$);
  t:=private.patched(d,'public.pos_sales_report(p_token text, p_location_id uuid, p_from date, p_to date)','public.pos_sales_report_turn(p_token text, p_location_id uuid, p_session_id uuid)');
  t:=private.patched(t,$a$  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'Rango de fechas inválido';
  END IF;
  v_start := p_from::timestamp AT TIME ZONE 'America/Guayaquil';
  v_end := (p_to + 1)::timestamp AT TIME ZONE 'America/Guayaquil';$a$,$a$  SELECT cs.opened_at, coalesce(cs.closed_at, now()) + interval '1 second' INTO v_start, v_end
    FROM public.cash_sessions cs WHERE cs.id = p_session_id AND cs.location_id = p_location_id;
  IF v_start IS NULL THEN RAISE EXCEPTION 'Turno no encontrado'; END IF;$a$);
  t:=private.patched(t,$a$t.status = 'PAID' AND t.paid_at >= v_start AND t.paid_at < v_end$a$,$a$t.status = 'PAID' AND t.cash_session_id = p_session_id$a$);
  t:=private.patched(t,$a$r.location_id = p_location_id AND r.created_at >= v_start AND r.created_at < v_end$a$,$a$r.location_id = p_location_id AND r.cash_session_id = p_session_id$a$);
  t:=private.patched(t,$a$cs.location_id = p_location_id AND m.created_at >= v_start AND m.created_at < v_end$a$,$a$cs.location_id = p_location_id AND cs.id = p_session_id$a$);
  t:=private.patched(t,$a$cs.location_id = p_location_id AND cs.closed_at >= v_start AND cs.closed_at < v_end$a$,$a$cs.location_id = p_location_id AND cs.id = p_session_id$a$);
  EXECUTE t;
  d:=private.patched(pg_get_functiondef('public.pos_sales_tickets'::regproc),'t.transfer_bank, t.total_cents, t.paid_at,','t.transfer_bank, t.cash_session_id, t.total_cents, t.paid_at,');
  d:=private.patched(d,$a$'transfer_bank', pg.transfer_bank,$a$,$a$'transfer_bank', pg.transfer_bank, 'cash_session_id', pg.cash_session_id,$a$);
  EXECUTE d;
  t:=private.patched(d,'public.pos_sales_tickets(p_token text, p_location_id uuid, p_from date, p_to date, p_search','public.pos_sales_tickets_turn(p_token text, p_location_id uuid, p_session_id uuid, p_search');
  t:=private.patched(t,$a$  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'Rango de fechas inválido';
  END IF;
  v_start := p_from::timestamp AT TIME ZONE 'America/Guayaquil';
  v_end := (p_to + 1)::timestamp AT TIME ZONE 'America/Guayaquil';$a$,'');
  t:=private.patched(t,$a$t.status = 'PAID' AND t.paid_at >= v_start AND t.paid_at < v_end$a$,$a$t.status = 'PAID' AND t.cash_session_id = p_session_id$a$);
  EXECUTE t;
END $r$;
REVOKE ALL ON FUNCTION public.pos_sales_report_turn(text,uuid,uuid), public.pos_sales_tickets_turn(text,uuid,uuid,text,text,integer,integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_sales_report_turn(text,uuid,uuid), public.pos_sales_tickets_turn(text,uuid,uuid,text,text,integer,integer) TO anon, authenticated;

-- Prueba con sesión temporal; se deshace sola. Lee los turnos reales sin tocarlos.
DO $t$ DECLARE loc uuid; dev uuid; op uuid; dop uuid; tok text:='tmp-turnos'; tok2 text:='tmp-cocina'; j jsonb; a jsonb; r record; cat uuid; oid uuid; s bigint; n bigint; BEGIN
 SELECT id INTO STRICT loc FROM locations WHERE name='ISIDRO AYORA'; SELECT id INTO STRICT dev FROM locations WHERE name='DESARROLLO';
 SELECT lm.profile_id INTO STRICT op FROM location_memberships lm JOIN profiles p ON p.id=lm.profile_id AND p.active WHERE lm.location_id=loc AND lm.active AND lm.role='ADMIN' LIMIT 1;
 SELECT lm.profile_id INTO STRICT dop FROM location_memberships lm JOIN profiles p ON p.id=lm.profile_id AND p.active WHERE lm.location_id=dev AND lm.active AND lm.role IN ('ADMIN','CAJA') LIMIT 1;
 BEGIN
  INSERT INTO pos_operator_sessions(token_hash,profile_id,location_id,expires_at) VALUES(encode(extensions.digest(tok,'sha256'),'hex'),op,loc,now()+interval '1 hour'),(encode(extensions.digest(tok2,'sha256'),'hex'),dop,dev,now()+interval '1 hour');
  j:=pos_sales_report(tok,loc,'2026-12-28','2026-12-28');
  ASSERT jsonb_array_length(j->'turns')=2,'turnos '||(j->'turns')::text;
  s:=0;n:=0;
  FOR r IN SELECT x->>'id' id,(x->>'total_cents')::bigint c FROM jsonb_array_elements(j->'turns') x LOOP
    a:=pos_sales_report_turn(tok,loc,r.id::uuid); ASSERT (a->>'gross_cents')::bigint=r.c,'total turno'; s:=s+r.c; n:=n+(a->>'tickets')::int;
    ASSERT (pos_sales_tickets_turn(tok,loc,r.id::uuid)->>'total_cents')::bigint=r.c,'cuentas turno';
    ASSERT (SELECT cash_sales_cents+transfer_sales_cents=(a->>'gross_cents')::bigint+(a->>'meal_cents')::bigint FROM cash_sessions WHERE id=r.id::uuid),'caja vs turno '||r.id;
  END LOOP;
  ASSERT s=(j->>'gross_cents')::bigint AND n=(j->>'tickets')::int,'suma del día';
  ASSERT jsonb_array_length(pos_sales_report(tok,loc,'2026-12-27','2026-12-28')->'turns')=0,'varios días';
  -- cocina: todo el pedido, una sola vez, con lo agregado y lo anulado
  SELECT id INTO cat FROM categories WHERE location_id=dev LIMIT 1;
  PERFORM pos_create_order(p_token=>tok2,p_location_id=>dev,p_operation_id=>gen_random_uuid(),p_customer_name=>'COCINA-TMP',p_notes=>'sin cebolla',p_items=>jsonb_build_array(jsonb_build_object('product_id',(SELECT id FROM products WHERE location_id=dev AND active LIMIT 1),'product_name',(SELECT name FROM products WHERE location_id=dev AND active LIMIT 1),'quantity',2,'unit_price_cents',(SELECT price_cents FROM products WHERE location_id=dev AND active LIMIT 1),'notes','bien cocido')));
  SELECT id INTO STRICT oid FROM orders WHERE customer_name='COCINA-TMP';
  j:=(SELECT x FROM jsonb_array_elements(pos_station_queue(tok2,dev,'COCINA',ARRAY['00000000-0000-0000-0000-000000000000'::uuid],now()-interval '1 minute')) x WHERE x->>'order_id'=oid::text);
  ASSERT j->>'kind'='NEW' AND j#>>'{items,0,notes}'='bien cocido' AND j#>>'{items,0,quantity}'='2','cola cocina '||coalesce(j::text,'vacía');
  PERFORM pos_station_mark(tok2,dev,'COCINA','NEW',j->'items');
  ASSERT NOT EXISTS(SELECT 1 FROM jsonb_array_elements(pos_station_queue(tok2,dev,'COCINA',ARRAY['00000000-0000-0000-0000-000000000000'::uuid],now()-interval '1 minute')) x WHERE x->>'order_id'=oid::text),'se repite';
  UPDATE orders SET status='CANCELLED' WHERE id=oid;
  ASSERT EXISTS(SELECT 1 FROM jsonb_array_elements(pos_station_queue(tok2,dev,'COCINA',ARRAY['00000000-0000-0000-0000-000000000000'::uuid],now()-interval '1 minute')) x WHERE x->>'order_id'=oid::text AND x->>'kind'='VOID'),'anulado';
  RAISE EXCEPTION USING ERRCODE='P0999';
 EXCEPTION WHEN SQLSTATE 'P0999' THEN NULL; END;
END $t$;
NOTIFY pgrst,'reload schema';
