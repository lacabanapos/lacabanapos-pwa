SET LOCAL lock_timeout='4s';
-- Banco al que llegó cada transferencia. Los totales de caja no cambian: el banco es un dato aparte.
-- Se guarda un código (PICHINCHA, GUAYAQUIL, PACIFICO, OTRO); un banco nuevo solo se agrega en las pantallas.
ALTER TABLE public.tickets ADD COLUMN transfer_bank text CHECK (transfer_bank ~ '^[A-Z]{3,20}$');
ALTER TABLE public.meal_service_payments ADD COLUMN transfer_bank text CHECK (transfer_bank ~ '^[A-Z]{3,20}$');

CREATE FUNCTION private.clear_transfer_bank() RETURNS trigger LANGUAGE plpgsql SET search_path TO '' AS $$
BEGIN IF NEW.payment_method IS DISTINCT FROM 'TRANSFER' THEN NEW.transfer_bank:=NULL; END IF; RETURN NEW; END $$;
CREATE TRIGGER tickets_clear_bank BEFORE UPDATE OF payment_method, transfer_bank ON public.tickets FOR EACH ROW EXECUTE FUNCTION private.clear_transfer_bank();

CREATE FUNCTION private.check_transfer_bank(p_method text, p_bank text) RETURNS void LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
BEGIN IF p_method='TRANSFER' AND (p_bank IS NULL OR p_bank !~ '^[A-Z]{3,20}$') THEN RAISE EXCEPTION 'Elige a qué banco llegó la transferencia'; END IF; END $$;

-- Cobran con las funciones de siempre y anotan el banco en la misma operación.
CREATE FUNCTION public.pos_create_and_pay_sale_bank(p_token text,p_location_id uuid,p_operation_id uuid,p_customer_name text,p_payment_method text,p_items jsonb,p_bank text) RETURNS public.tickets
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v tickets%rowtype;
BEGIN
  PERFORM private.check_transfer_bank(p_payment_method,p_bank);
  v:=pos_create_and_pay_sale(p_token,p_location_id,p_operation_id,p_customer_name,p_payment_method,p_items);
  IF v.payment_method='TRANSFER' THEN UPDATE tickets SET transfer_bank=p_bank WHERE id=v.id RETURNING * INTO v; END IF;
  RETURN v;
END $$;
CREATE FUNCTION public.pos_charge_order_with_edits_bank(p_order_id uuid,p_cashier_id uuid,p_payment_method text,p_session_token text,p_lines jsonb,p_bank text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v jsonb;
BEGIN
  PERFORM private.check_transfer_bank(p_payment_method,p_bank);
  v:=pos_charge_order_with_edits(p_order_id,p_cashier_id,p_payment_method,p_session_token,p_lines);
  UPDATE tickets SET transfer_bank=p_bank WHERE id=(v#>>'{ticket,id}')::uuid AND payment_method='TRANSFER' AND status='PAID' AND transfer_bank IS NULL;
  RETURN v;
END $$;
CREATE FUNCTION public.pos_split_order_into_accounts_bank(p_token text,p_order_id uuid,p_operation_id uuid,p_lines jsonb,p_accounts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v jsonb; a record;
BEGIN
  FOR a IN SELECT value FROM jsonb_array_elements(p_accounts) LOOP PERFORM private.check_transfer_bank(a.value->>'payment_method',a.value->>'transfer_bank'); END LOOP;
  v:=pos_split_order_into_accounts(p_token,p_order_id,p_operation_id,p_lines,p_accounts);
  UPDATE tickets t SET transfer_bank=p_accounts->t.split_account_index->>'transfer_bank'
    WHERE t.order_id=p_order_id AND t.split_operation_id=p_operation_id AND t.payment_method='TRANSFER' AND t.transfer_bank IS NULL;
  RETURN v;
END $$;
CREATE FUNCTION public.pos_meal_service_register_payment_bank(p_token text,p_location_id uuid,p_account_id uuid,p_session_id uuid,p_amount_cents integer,p_payment_method text,p_notes text,p_operation_id uuid,p_bank text) RETURNS public.meal_service_payments
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v meal_service_payments%rowtype;
BEGIN
  PERFORM private.check_transfer_bank(p_payment_method,p_bank);
  v:=pos_meal_service_register_payment(p_token,p_location_id,p_account_id,p_session_id,p_amount_cents,p_payment_method,p_notes,p_operation_id);
  IF v.payment_method='TRANSFER' THEN UPDATE meal_service_payments SET transfer_bank=p_bank WHERE id=v.id RETURNING * INTO v; END IF;
  RETURN v;
END $$;
-- Corrige el medio de pago o solo el banco (esto último no mueve dinero de la caja).
CREATE FUNCTION public.pos_correct_ticket_payment_bank(p_token text,p_location_id uuid,p_ticket_id uuid,p_payment_method text,p_bank text,p_reason text) RETURNS public.tickets
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v tickets%rowtype; v_old text; v_user uuid;
BEGIN
  PERFORM private.check_transfer_bank(p_payment_method,p_bank);
  SELECT transfer_bank INTO v_old FROM tickets WHERE id=p_ticket_id AND location_id=p_location_id;
  v:=pos_correct_ticket_payment_method(p_token,p_location_id,p_ticket_id,p_payment_method,p_reason);
  IF v.payment_method='TRANSFER' AND v.transfer_bank IS DISTINCT FROM p_bank THEN
    UPDATE tickets SET transfer_bank=p_bank WHERE id=v.id RETURNING * INTO v;
    SELECT user_id INTO v_user FROM pos_operator_for_token(p_token,p_location_id);
    INSERT INTO audit_events(actor_id,entity_type,entity_id,action,payload) VALUES(v_user,'ticket',v.id,'TRANSFER_BANK_SET',jsonb_build_object('from',v_old,'to',p_bank,'reason',trim(p_reason),'cash_session_id',v.cash_session_id,'total_cents',v.total_cents));
  END IF;
  RETURN v;
END $$;
DO $g$ DECLARE f text; BEGIN
  FOREACH f IN ARRAY ARRAY['public.pos_create_and_pay_sale_bank(text,uuid,uuid,text,text,jsonb,text)','public.pos_charge_order_with_edits_bank(uuid,uuid,text,text,jsonb,text)','public.pos_split_order_into_accounts_bank(text,uuid,uuid,jsonb,jsonb)','public.pos_meal_service_register_payment_bank(text,uuid,uuid,uuid,integer,text,text,uuid,text)','public.pos_correct_ticket_payment_bank(text,uuid,uuid,text,text,text)'] LOOP
    EXECUTE 'REVOKE ALL ON FUNCTION '||f||' FROM PUBLIC'; EXECUTE 'GRANT EXECUTE ON FUNCTION '||f||' TO anon, authenticated'; END LOOP; END $g$;

-- Lecturas: se agrega el banco a lo que ya devolvían.
CREATE FUNCTION private.patch_fn(p_fn regprocedure, p_from text, p_to text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d text:=pg_get_functiondef(p_fn); BEGIN
  IF (length(d)-length(replace(d,p_from,'')))/length(p_from)<>1 THEN RAISE EXCEPTION 'No se pudo ajustar %: %',p_fn,left(p_from,60); END IF;
  EXECUTE replace(d,p_from,p_to); END $$;
SELECT private.patch_fn('public.pos_sales_report(text,uuid,date,date)','SELECT t.id, t.order_id, t.total_cents,','SELECT t.id, t.order_id, t.total_cents, t.transfer_bank,');
SELECT private.patch_fn('public.pos_sales_report(text,uuid,date,date)',$a$    'refund_cents', (SELECT total FROM refunds)$a$,$a$    'transfer_banks', (SELECT coalesce(jsonb_agg(jsonb_build_object('bank',z.transfer_bank,'count',z.n,'total_cents',z.c) ORDER BY z.c DESC),'[]'::jsonb)
       FROM (SELECT transfer_bank, count(*) n, sum(total_cents) c FROM paid WHERE method='TRANSFER' GROUP BY 1) z),
    'refund_cents', (SELECT total FROM refunds)$a$);
SELECT private.patch_fn('public.pos_sales_tickets(text,uuid,date,date,text,text,integer,integer)','SELECT t.id, t.order_id, t.code, t.payment_method,','SELECT t.id, t.order_id, t.code, t.payment_method, t.transfer_bank,');
SELECT private.patch_fn('public.pos_sales_tickets(text,uuid,date,date,text,text,integer,integer)',$a$'payment_method', pg.payment_method,$a$,$a$'payment_method', pg.payment_method, 'transfer_bank', pg.transfer_bank,$a$);
SELECT private.patch_fn('public.pos_get_cash_session_detail(text,uuid,uuid)',$a$t.payment_method, t.total_cents, 'TICKET'::text AS movement_type$a$,$a$t.payment_method, t.total_cents, 'TICKET'::text AS movement_type, t.transfer_bank$a$);
SELECT private.patch_fn('public.pos_get_cash_session_detail(text,uuid,uuid)',$a$pm.amount_cents, 'ALMUERZOS'::text$a$,$a$pm.amount_cents, 'ALMUERZOS'::text, pm.transfer_bank$a$);
SELECT private.patch_fn('public.pos_get_cash_session_detail(text,uuid,uuid)',$a$-r.amount_cents, 'DEVOLUCION'::text$a$,$a$-r.amount_cents, 'DEVOLUCION'::text, CASE WHEN r.payment_method = 'TRANSFER' THEN t.transfer_bank END$a$);
SELECT private.patch_fn('public.pos_get_cash_session_detail(text,uuid,uuid)',$a$(x.value->>'amount_cents')::integer, 'ADICIONAL'::text$a$,$a$(x.value->>'amount_cents')::integer, 'ADICIONAL'::text, NULL::text$a$);
SELECT private.patch_fn('public.pos_get_cash_session_detail(text,uuid,uuid)',$a$'payment_method', m.payment_method, 'total_cents', m.total_cents)$a$,$a$'payment_method', m.payment_method, 'transfer_bank', m.transfer_bank, 'total_cents', m.total_cents)$a$);
SELECT private.patch_fn('public.pos_get_cash_session_detail(text,uuid,uuid)',$a$    'sales', COALESCE(($a$,$a$    'transfer_banks', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('bank', z.transfer_bank, 'count', z.n, 'total_cents', z.c) ORDER BY z.c DESC)
      FROM (SELECT m.transfer_bank, pg_catalog.count(*) FILTER (WHERE m.total_cents > 0) AS n, pg_catalog.sum(m.total_cents) AS c FROM sale_movements m WHERE m.payment_method = 'TRANSFER' GROUP BY 1) z
    ), '[]'::pg_catalog.jsonb),
    'sales', COALESCE(($a$);
DO $h$ DECLARE d text:=pg_get_functiondef('public.pos_get_sales_history(text,uuid,integer)'::regprocedure); n text; BEGIN
  n:=replace(d,'removed_at timestamp with time zone, removed_by text)','removed_at timestamp with time zone, removed_by text, transfer_bank text)');
  n:=replace(n,'(SELECT rp.username FROM public.profiles rp WHERE rp.id=o.removed_by)','(SELECT rp.username FROM public.profiles rp WHERE rp.id=o.removed_by), t.transfer_bank');
  IF length(n)-length(d)<>length(', transfer_bank text')+length(', t.transfer_bank') THEN RAISE EXCEPTION 'historial'; END IF;
  DROP FUNCTION public.pos_get_sales_history(text,uuid,integer); EXECUTE n;
  REVOKE ALL ON FUNCTION public.pos_get_sales_history(text,uuid,integer) FROM PUBLIC;
  GRANT EXECUTE ON FUNCTION public.pos_get_sales_history(text,uuid,integer) TO anon, authenticated, service_role;
END $h$;
DROP FUNCTION private.patch_fn(regprocedure,text,text);

-- Prueba completa en DESARROLLO; se deshace sola.
DO $t$ DECLARE loc uuid; op uuid; ses uuid; biz uuid; tk tickets%rowtype; j jsonb; s text; oid uuid; prod uuid; tok text:='tmp-banco'; hoy date:=(now() AT TIME ZONE 'America/Guayaquil')::date; opid uuid:=gen_random_uuid(); it jsonb; BEGIN
 SELECT id,business_id INTO STRICT loc,biz FROM locations WHERE name='DESARROLLO';
 SELECT lm.profile_id INTO STRICT op FROM location_memberships lm JOIN profiles p ON p.id=lm.profile_id AND p.active WHERE lm.location_id=loc AND lm.active AND lm.role IN ('ADMIN','CAJA') LIMIT 1;
 BEGIN
  INSERT INTO pos_operator_sessions(token_hash,profile_id,location_id,expires_at) VALUES(encode(extensions.digest(tok,'sha256'),'hex'),op,loc,now()+interval '1 hour');
  UPDATE cash_sessions SET status='CLOSED',closed_at=now() WHERE location_id=loc AND status='OPEN';
  INSERT INTO cash_sessions(business_id,location_id,opened_by,opening_cents,status,shift) VALUES(biz,loc,op,0,'OPEN','OTRO') RETURNING id INTO ses;
  it:='[{"product_name":"Prueba","quantity":1,"unit_price_cents":500,"notes":""}]';
  BEGIN PERFORM pos_create_and_pay_sale_bank(tok,loc,gen_random_uuid(),'x','TRANSFER',it,NULL); s:='mal'; EXCEPTION WHEN others THEN s:=sqlerrm; END; ASSERT s LIKE 'Elige a qué banco%', s;
  tk:=pos_create_and_pay_sale_bank(tok,loc,opid,'x','TRANSFER',it,'PICHINCHA'); ASSERT tk.transfer_bank='PICHINCHA','venta';
  tk:=pos_create_and_pay_sale_bank(tok,loc,opid,'x','TRANSFER',it,'PICHINCHA');
  ASSERT (SELECT transfer_sales_cents FROM cash_sessions WHERE id=ses)=500,'doble cobro';
  tk:=pos_create_and_pay_sale_bank(tok,loc,gen_random_uuid(),'x','CASH',it,NULL); ASSERT tk.transfer_bank IS NULL,'efectivo';
  tk:=pos_correct_ticket_payment_bank(tok,loc,tk.id,'TRANSFER','GUAYAQUIL','prueba'); ASSERT tk.transfer_bank='GUAYAQUIL' AND tk.payment_method='TRANSFER','corregir';
  tk:=pos_correct_ticket_payment_bank(tok,loc,tk.id,'TRANSFER','OTRO','prueba'); ASSERT tk.transfer_bank='OTRO','solo banco';
  ASSERT (SELECT transfer_sales_cents=1000 AND cash_sales_cents=0 FROM cash_sessions WHERE id=ses),'totales';
  -- caja vieja: sigue cobrando sin banco
  tk:=pos_create_and_pay_sale(tok,loc,gen_random_uuid(),'x','TRANSFER',it); ASSERT tk.transfer_bank IS NULL,'caja vieja';
  -- pedido normal y cuenta dividida
  INSERT INTO products(name,price_cents,category_id,active,business_id,location_id) VALUES('BANCO-TMP',300,(SELECT id FROM categories WHERE location_id=loc LIMIT 1),true,biz,loc) RETURNING id INTO prod;
  FOR i IN 1..2 LOOP
    PERFORM pos_create_order(p_token=>tok,p_location_id=>loc,p_operation_id=>gen_random_uuid(),p_customer_name=>'BANCO-TMP'||i,p_notes=>null,p_items=>jsonb_build_array(jsonb_build_object('product_id',prod,'product_name','BANCO-TMP','quantity',2,'unit_price_cents',300,'notes','')));
    SELECT id INTO STRICT oid FROM orders WHERE customer_name='BANCO-TMP'||i; UPDATE orders SET status='READY' WHERE id=oid;
    it:=(SELECT jsonb_agg(jsonb_build_object('order_item_id',id,'quantity',quantity,'notes','')) FROM order_items WHERE order_id=oid);
    IF i=1 THEN j:=pos_charge_order_with_edits_bank(oid,op,'TRANSFER',tok,it,'PICHINCHA'); ASSERT (SELECT transfer_bank FROM tickets WHERE order_id=oid)='PICHINCHA','pedido';
    ELSE j:=pos_split_order_into_accounts_bank(tok,oid,gen_random_uuid(),it,'[{"payment_method":"TRANSFER","transfer_bank":"GUAYAQUIL","items":[],"amount_cents":300},{"payment_method":"CASH","items":[],"amount_cents":300}]');
      ASSERT (SELECT array_agg(coalesce(transfer_bank,'-') ORDER BY split_account_index) FROM tickets WHERE order_id=oid)=ARRAY['GUAYAQUIL','-'],'dividida'; END IF;
  END LOOP;
  j:=pos_get_cash_session_detail(tok,loc,ses);
  ASSERT (SELECT sum((x->>'total_cents')::int) FROM jsonb_array_elements(j->'transfer_banks') x)=(SELECT transfer_sales_cents FROM cash_sessions WHERE id=ses),'suma por banco '||(j->'transfer_banks')::text;
  ASSERT jsonb_array_length(j->'transfer_banks')=4,'grupos';
  j:=pos_sales_report(tok,loc,hoy,hoy); ASSERT (SELECT sum((x->>'total_cents')::int) FROM jsonb_array_elements(j->'transfer_banks') x)=(j->>'transfer_cents')::int,'reporte';
  j:=pos_sales_tickets(tok,loc,hoy,hoy); ASSERT j::text LIKE '%"transfer_bank": "PICHINCHA"%','cuentas';
  ASSERT EXISTS(SELECT 1 FROM pos_get_sales_history(tok,loc,20) h WHERE h.transfer_bank='OTRO'),'historial';
  RAISE EXCEPTION USING ERRCODE='P0999';
 EXCEPTION WHEN SQLSTATE 'P0999' THEN NULL; END;
 IF EXISTS(SELECT 1 FROM tickets WHERE transfer_bank IS NOT NULL) OR EXISTS(SELECT 1 FROM orders WHERE customer_name LIKE 'BANCO-TMP%') THEN RAISE EXCEPTION 'quedó la prueba'; END IF;
END $t$;
NOTIFY pgrst,'reload schema';
