SET LOCAL lock_timeout='4s';
CREATE EXTENSION IF NOT EXISTS pg_net WITH SCHEMA extensions;

-- Un celular = una suscripción. Solo el servidor la lee.
CREATE TABLE public.push_subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  endpoint text NOT NULL UNIQUE,
  p256dh text NOT NULL, auth text NOT NULL,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  business_id uuid NOT NULL REFERENCES public.businesses(id) ON DELETE CASCADE,
  location_id uuid REFERENCES public.locations(id) ON DELETE CASCADE,
  role text NOT NULL, session_hash text NOT NULL,
  tested_at timestamptz, updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON public.push_subscriptions(business_id, location_id);
CREATE INDEX ON public.push_subscriptions(profile_id);
CREATE TABLE public.push_outbox (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), kind text NOT NULL, ref_id uuid, location_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(), claimed_at timestamptz
);
CREATE INDEX ON public.push_outbox(created_at);
-- Las llaves las crea y guarda la propia función de envío; nadie las ve.
CREATE TABLE public.push_config (one boolean PRIMARY KEY DEFAULT true CHECK (one), public_key text NOT NULL, private_key text NOT NULL);
ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.push_outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.push_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.push_subscriptions, public.push_outbox, public.push_config FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.push_keys(p_public text DEFAULT NULL, p_private text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
BEGIN
  IF p_public IS NOT NULL AND p_private IS NOT NULL THEN INSERT INTO push_config(public_key,private_key) VALUES(p_public,p_private) ON CONFLICT DO NOTHING; END IF;
  RETURN (SELECT jsonb_build_object('publicKey',public_key,'privateKey',private_key) FROM push_config);
END $$;
CREATE FUNCTION public.pos_push_public_key() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$ SELECT public_key FROM push_config $$;

CREATE FUNCTION private.push_notify(p_kind text, p_ref uuid, p_location uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v_id uuid;
BEGIN
  INSERT INTO push_outbox(kind,ref_id,location_id) VALUES(p_kind,p_ref,p_location) RETURNING id INTO v_id;
  PERFORM net.http_post(url:='https://fampznommtvpdxujqcgm.supabase.co/functions/v1/enviar-avisos', body:=jsonb_build_object('id',v_id));
EXCEPTION WHEN others THEN RAISE WARNING 'aviso no enviado: %', sqlerrm; -- un aviso nunca frena un pedido ni un cierre
END $$;

CREATE FUNCTION private.push_on_order() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
BEGIN
  IF tg_op='INSERT' THEN
    IF new.status='RECEIVED' THEN PERFORM private.push_notify('ORDER_NEW',new.id,new.location_id); END IF;
  ELSIF new.status='READY' AND old.status IN ('RECEIVED','PREPARING') THEN PERFORM private.push_notify('ORDER_READY',new.id,new.location_id);
  ELSIF new.status='CANCELLED' AND old.status IN ('RECEIVED','PREPARING') THEN PERFORM private.push_notify('ORDER_CANCELLED',new.id,new.location_id);
  ELSIF new.status='CANCELLED' AND old.status IN ('READY','SERVED') THEN PERFORM private.push_notify('ORDER_CANCELLED_LATE',new.id,new.location_id);
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER orders_push AFTER INSERT OR UPDATE OF status ON public.orders FOR EACH ROW EXECUTE FUNCTION private.push_on_order();
CREATE FUNCTION private.push_on_edit() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
BEGIN PERFORM private.push_notify('ORDER_EDITED',new.order_id,(SELECT location_id FROM orders WHERE id=new.order_id)); RETURN NULL; END $$;
CREATE TRIGGER order_edits_push AFTER INSERT ON public.order_item_addition_requests FOR EACH ROW EXECUTE FUNCTION private.push_on_edit();
CREATE FUNCTION private.push_on_cash() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
BEGIN PERFORM private.push_notify('CASH_CLOSED',new.id,new.location_id); RETURN NULL; END $$;
CREATE TRIGGER cash_sessions_push AFTER UPDATE OF status ON public.cash_sessions FOR EACH ROW WHEN (new.status='CLOSED' AND old.status='OPEN') EXECUTE FUNCTION private.push_on_cash();

CREATE FUNCTION public.pos_push_subscribe(p_token text, p_endpoint text, p_p256dh text, p_auth text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE s record; v_hash text := encode(extensions.digest(coalesce(p_token,''),'sha256'),'hex'); v_business uuid; v_role text; v_owner boolean;
BEGIN
  SELECT x.profile_id,x.location_id,x.business_id INTO s FROM pos_operator_sessions x JOIN profiles p ON p.id=x.profile_id AND p.active WHERE x.token_hash=v_hash AND x.expires_at>now();
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesión vencida o no autorizada'; END IF;
  -- Solo servicios de notificaciones reales: Google, Apple, Mozilla y Microsoft.
  IF p_endpoint !~ '^https://(fcm\.googleapis\.com|[a-z0-9-]+\.push\.apple\.com|updates\.push\.services\.mozilla\.com|[a-z0-9.-]+\.notify\.windows\.com)/' OR length(p_endpoint)>1000
     OR length(coalesce(p_p256dh,'')) NOT BETWEEN 80 AND 100 OR length(coalesce(p_auth,'')) NOT BETWEEN 20 AND 30 THEN RAISE EXCEPTION 'Este navegador no permite notificaciones'; END IF;
  v_business := coalesce(s.business_id,(SELECT business_id FROM locations WHERE id=s.location_id));
  v_owner := EXISTS(SELECT 1 FROM business_memberships bm JOIN profiles p ON p.id=bm.user_id WHERE bm.user_id=s.profile_id AND bm.business_id=v_business AND bm.active AND (bm.role='OWNER' OR p.platform_role='SUPERADMIN'));
  v_role := CASE WHEN v_owner THEN 'OWNER' ELSE (SELECT role FROM location_memberships WHERE profile_id=s.profile_id AND location_id=s.location_id AND active) END;
  IF v_role IS NULL OR v_business IS NULL THEN RAISE EXCEPTION 'Sesión vencida o no autorizada'; END IF;
  INSERT INTO push_subscriptions(endpoint,p256dh,auth,profile_id,business_id,location_id,role,session_hash)
    VALUES(p_endpoint,p_p256dh,p_auth,s.profile_id,v_business,CASE WHEN v_owner THEN NULL ELSE s.location_id END,v_role,v_hash)
    ON CONFLICT(endpoint) DO UPDATE SET p256dh=excluded.p256dh,auth=excluded.auth,profile_id=excluded.profile_id,business_id=excluded.business_id,
      location_id=excluded.location_id,role=excluded.role,session_hash=excluded.session_hash,updated_at=now();
  RETURN true;
END $$;
CREATE FUNCTION public.pos_push_unsubscribe(p_endpoint text) RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
  WITH d AS (DELETE FROM push_subscriptions WHERE endpoint=p_endpoint RETURNING 1) SELECT EXISTS(SELECT 1 FROM d) $$;
CREATE FUNCTION public.pos_push_test(p_token text, p_endpoint text) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v_id uuid;
BEGIN
  UPDATE push_subscriptions SET tested_at=now() WHERE endpoint=p_endpoint AND session_hash=encode(extensions.digest(coalesce(p_token,''),'sha256'),'hex') AND (tested_at IS NULL OR tested_at<now()-interval '15 seconds') RETURNING id INTO v_id;
  IF v_id IS NULL THEN RAISE EXCEPTION 'Espera unos segundos y prueba otra vez'; END IF;
  PERFORM private.push_notify('TEST',v_id,NULL);
  RETURN true;
END $$;

-- Arma el texto y los destinatarios con los datos ya guardados. Cada aviso se entrega una sola vez.
CREATE FUNCTION public.push_claim(p_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
DECLARE b push_outbox%rowtype; o orders%rowtype; c cash_sessions%rowtype; a record; v_business uuid; v_loc text; v_many boolean;
  v_title text; v_body text; v_to text; v_actor uuid; v_items text; v_grill boolean := false; v_total bigint; v_cash integer; v_pending integer; v_tag text; v_ttl integer := 1800;
  m CONSTANT text := 'FM999G999G990D00';
BEGIN
  UPDATE push_outbox SET claimed_at=now() WHERE id=p_id AND claimed_at IS NULL AND created_at>now()-interval '30 minutes' RETURNING * INTO b;
  IF NOT FOUND THEN RETURN '[]'::jsonb; END IF;
  DELETE FROM push_outbox WHERE created_at<now()-interval '7 days';
  IF b.kind='TEST' THEN
    RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',id,'endpoint',endpoint,'p256dh',p256dh,'auth',auth,'ttl',300,'title','Notificaciones activadas','body','Así te van a llegar los avisos de La Cabaña.','tag','prueba')) FROM push_subscriptions WHERE id=b.ref_id),'[]'::jsonb);
  END IF;
  SELECT l.business_id,l.name INTO v_business,v_loc FROM locations l WHERE l.id=b.location_id;
  v_many := (SELECT count(*)>1 FROM locations WHERE business_id=v_business AND active AND NOT hidden);
  v_tag := b.ref_id::text;
  IF b.kind LIKE 'ORDER%' THEN
    SELECT * INTO o FROM orders WHERE id=b.ref_id; IF NOT FOUND THEN RETURN '[]'::jsonb; END IF;
    SELECT string_agg(oi.quantity||' '||oi.product_name,', ' ORDER BY oi.created_at), sum(oi.quantity::bigint*oi.unit_price_cents),
      bool_or(oi.product_name ~* '\masad[oa]s?\M' OR coalesce(oi.notes,'') ~* '\m(asador|asadero|(incluye|con) asado)\M' OR coalesce(ca.name,'') ~* 'asado|parrilla')
      INTO v_items,v_total,v_grill FROM order_items oi LEFT JOIN products pr ON pr.id=oi.product_id LEFT JOIN categories ca ON ca.id=pr.category_id WHERE oi.order_id=o.id;
    v_body := left(coalesce(v_items,''),160);
    IF b.kind='ORDER_NEW' AND o.status='RECEIVED' THEN v_to:='KITCHEN'; v_title:='Pedido nuevo: '||coalesce(nullif(o.customer_name,''),'sin nombre');
    ELSIF b.kind='ORDER_READY' AND o.status='READY' THEN v_to:='WAITER'; v_title:='Listo para servir: '||coalesce(nullif(o.customer_name,''),'sin nombre');
    ELSIF b.kind='ORDER_CANCELLED' THEN v_to:='KITCHEN'; v_title:='Anulado: '||coalesce(nullif(o.customer_name,''),'sin nombre'); v_body:='No preparar. '||v_body;
    ELSIF b.kind='ORDER_EDITED' AND o.status IN ('RECEIVED','PREPARING') THEN v_to:='KITCHEN'; v_title:='Cambió el pedido de '||coalesce(nullif(o.customer_name,''),'sin nombre');
      v_body := left(concat_ws('. ',(SELECT string_agg(x,'. ') FROM jsonb_array_elements_text(coalesce(o.kitchen_changes,'[]'::jsonb)) x),
        (SELECT 'Agregaron: '||string_agg(oi.quantity||' '||oi.product_name,', ') FROM order_items oi WHERE oi.order_id=o.id AND oi.created_at=b.created_at AND oi.created_at>o.created_at)),200);
    ELSIF b.kind='ORDER_CANCELLED_LATE' THEN v_to:='ADMIN'; v_ttl:=86400;
      SELECT e.actor_id,p.username,e.payload->>'reason' AS reason INTO a FROM audit_events e LEFT JOIN profiles p ON p.id=e.actor_id WHERE e.entity_id=o.id AND e.action='UNPAID_ORDER_CANCELLED' ORDER BY e.created_at DESC LIMIT 1;
      v_actor:=a.actor_id; v_title:='Anularon un pedido ya despachado';
      v_body:=left(coalesce(nullif(o.customer_name,''),'Sin nombre')||', $'||to_char(coalesce(v_total,0)/100.0,m)||coalesce('. Lo anuló '||a.username,'')||coalesce('. Motivo: '||a.reason,''),200);
    END IF;
  ELSIF b.kind='CASH_CLOSED' THEN
    SELECT * INTO c FROM cash_sessions WHERE id=b.ref_id; v_to:='ADMIN'; v_ttl:=86400; v_actor:=c.closed_by;
    v_cash:=coalesce(c.difference_cents,0)-coalesce(c.transfer_difference_cents,0);
    v_pending:=(SELECT count(*) FROM tickets t JOIN orders od ON od.id=t.order_id AND od.status<>'CANCELLED' WHERE t.location_id=c.location_id AND t.status='PENDING');
    v_title:='Cerraron la caja: '||CASE WHEN coalesce(c.difference_cents,0)=0 AND v_cash=0 THEN 'todo cuadra' WHEN c.difference_cents>=0 THEN 'sobran $'||to_char(c.difference_cents/100.0,m) ELSE 'faltan $'||to_char(-c.difference_cents/100.0,m) END;
    v_body:='Ventas $'||to_char((c.cash_sales_cents+c.transfer_sales_cents)/100.0,m)||CASE v_pending WHEN 0 THEN '' WHEN 1 THEN '. Quedó 1 cuenta sin cobrar' ELSE '. Quedaron '||v_pending||' cuentas sin cobrar' END;
  END IF;
  IF v_to IS NULL THEN RETURN '[]'::jsonb; END IF;
  RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',s.id,'endpoint',s.endpoint,'p256dh',s.p256dh,'auth',s.auth,'ttl',v_ttl,'tag',v_tag,'title',v_title,
      'body',CASE WHEN s.role='OWNER' AND v_many THEN v_loc||'. ' ELSE '' END||coalesce(v_body,'')))
    FROM push_subscriptions s JOIN profiles p ON p.id=s.profile_id AND p.active
    LEFT JOIN pos_operator_sessions ps ON ps.token_hash=s.session_hash AND ps.expires_at>now()
    WHERE s.business_id=v_business AND (s.role='OWNER' OR (s.location_id=b.location_id AND EXISTS(SELECT 1 FROM location_memberships lm WHERE lm.profile_id=s.profile_id AND lm.location_id=s.location_id AND lm.active)))
      AND CASE v_to
        WHEN 'WAITER' THEN s.profile_id=o.waiter_id AND ps.token_hash IS NOT NULL
        -- Cocina: solo quien usó la app en las últimas 4 horas, para no sonar en su casa.
        WHEN 'KITCHEN' THEN s.role IN ('COCINA','ASADOR') AND ps.expires_at>now()+interval '8 hours' AND (s.role='COCINA' OR v_grill)
        ELSE s.role IN ('OWNER','ADMIN') AND s.profile_id IS DISTINCT FROM v_actor END),'[]'::jsonb);
END $$;
CREATE FUNCTION public.push_drop(p_ids uuid[]) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$ DELETE FROM push_subscriptions WHERE id=ANY(p_ids) $$;

REVOKE ALL ON FUNCTION public.push_keys(text,text), public.push_claim(uuid), public.push_drop(uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.push_keys(text,text), public.push_claim(uuid), public.push_drop(uuid[]) TO service_role;
REVOKE ALL ON FUNCTION private.push_notify(text,uuid,uuid), private.push_on_order(), private.push_on_edit(), private.push_on_cash() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pos_push_public_key(), public.pos_push_subscribe(text,text,text,text), public.pos_push_unsubscribe(text), public.pos_push_test(text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_push_public_key(), public.pos_push_subscribe(text,text,text,text), public.pos_push_unsubscribe(text), public.pos_push_test(text,text) TO anon, authenticated;

-- Prueba completa que se deshace sola.
DO $t$
DECLARE loc uuid; w uuid; co uuid; asa uuid; adm uuid; own uuid; oid uuid; alm uuid; pol uuid; j jsonb; k text:=repeat('B',87); r record; s text; x uuid;
BEGIN
 BEGIN
  SELECT id INTO loc FROM locations WHERE name='ISIDRO AYORA' AND active;
  SELECT profile_id INTO w FROM location_memberships lm JOIN profiles p ON p.id=profile_id WHERE lm.location_id=loc AND lm.role='MESERO' AND lm.active AND p.active LIMIT 1;
  SELECT profile_id INTO co FROM location_memberships lm JOIN profiles p ON p.id=profile_id WHERE lm.location_id=loc AND lm.role='COCINA' AND lm.active AND p.active LIMIT 1;
  SELECT profile_id INTO asa FROM location_memberships lm JOIN profiles p ON p.id=profile_id WHERE lm.location_id=loc AND lm.role='ASADOR' AND lm.active AND p.active LIMIT 1;
  SELECT profile_id INTO adm FROM location_memberships lm JOIN profiles p ON p.id=profile_id WHERE lm.location_id=loc AND p.username='admin' AND lm.active LIMIT 1;
  SELECT id INTO own FROM profiles WHERE username='dueno';
  FOR r IN SELECT * FROM (VALUES('m',w),('c',co),('a',asa),('d',adm),('o',own)) v(t,pid) LOOP
    INSERT INTO pos_operator_sessions(token_hash,profile_id,location_id,expires_at) VALUES(encode(extensions.digest('tmp-'||r.t,'sha256'),'hex'),r.pid,loc,now()+interval '12 hours');
    PERFORM pos_push_subscribe('tmp-'||r.t,'https://fcm.googleapis.com/fcm/send/tmp-'||r.t,k,repeat('A',22));
  END LOOP;
  BEGIN PERFORM pos_push_subscribe('tmp-m','https://malo.com/x',k,repeat('A',22)); s:='mal'; EXCEPTION WHEN others THEN s:=sqlerrm; END; ASSERT s LIKE 'Este navegador%', s;
  SELECT id INTO alm FROM products WHERE location_id=loc AND name='Almuerzo' AND active LIMIT 1; SELECT id INTO pol FROM products WHERE location_id=loc AND name='Asado de pollo' AND active LIMIT 1;
  PERFORM pos_create_order(p_token=>'tmp-m',p_location_id=>loc,p_operation_id=>gen_random_uuid(),p_customer_name=>'PRUEBA-TMP',p_notes=>null,p_items=>jsonb_build_array(jsonb_build_object('product_id',alm,'product_name','Almuerzo','quantity',2,'unit_price_cents',300,'notes','')));
  SELECT id INTO STRICT oid FROM orders WHERE customer_name='PRUEBA-TMP';
  SELECT id INTO STRICT x FROM push_outbox WHERE ref_id=oid AND kind='ORDER_NEW'; j:=push_claim(x);
  SELECT string_agg(right(e->>'endpoint',1),'' ORDER BY e->>'endpoint') INTO s FROM jsonb_array_elements(j) e WHERE e->>'endpoint' LIKE '%tmp-%'; ASSERT s='c','nuevo '||coalesce(j::text,'-');
  ASSERT j#>>'{0,body}'='2 Almuerzo', j::text; ASSERT push_claim(x)='[]'::jsonb,'doble entrega';
  UPDATE push_outbox SET claimed_at=now() WHERE claimed_at IS NULL;
  PERFORM pos_edit_order('tmp-m',oid,gen_random_uuid(),jsonb_build_array(jsonb_build_object('product_id',pol,'quantity',1)));
  SELECT id INTO STRICT x FROM push_outbox WHERE kind='ORDER_EDITED' AND claimed_at IS NULL; j:=push_claim(x);
  SELECT string_agg(right(e->>'endpoint',1),'' ORDER BY e->>'endpoint') INTO s FROM jsonb_array_elements(j) e WHERE e->>'endpoint' LIKE '%tmp-%'; ASSERT s='ac','editado '||j::text;
  PERFORM pos_update_order_status('tmp-d',oid,'PREPARING'); PERFORM pos_update_order_status('tmp-d',oid,'READY');
  SELECT id INTO STRICT x FROM push_outbox WHERE kind='ORDER_READY' AND claimed_at IS NULL; j:=push_claim(x);
  SELECT string_agg(right(e->>'endpoint',1),'') INTO s FROM jsonb_array_elements(j) e WHERE e->>'endpoint' LIKE '%tmp-%'; ASSERT s='m','listo '||j::text;
  PERFORM pos_cancel_unpaid_order('tmp-d',oid,'Error al tomarlo');
  SELECT id INTO STRICT x FROM push_outbox WHERE kind='ORDER_CANCELLED_LATE' AND claimed_at IS NULL; j:=push_claim(x);
  SELECT string_agg(right(e->>'endpoint',1),'') INTO s FROM jsonb_array_elements(j) e WHERE e->>'endpoint' LIKE '%tmp-%'; ASSERT s='o','anulado '||j::text;
  ASSERT j#>>'{0,body}' LIKE '%PRUEBA-TMP, $10.00. Lo anuló admin. Motivo: Error al tomarlo', j::text;
  INSERT INTO push_outbox(kind,ref_id,location_id) SELECT 'CASH_CLOSED',cs.id,loc FROM cash_sessions cs WHERE cs.location_id=loc AND cs.status='CLOSED' ORDER BY closed_at DESC LIMIT 1 RETURNING id INTO x; j:=push_claim(x);
  ASSERT j#>>'{0,title}' LIKE 'Cerraron la caja: %' AND j#>>'{0,body}' LIKE '%Ventas $%', 'caja '||j::text;
  RAISE EXCEPTION USING ERRCODE='P0999', MESSAGE='deshacer';
 EXCEPTION WHEN SQLSTATE 'P0999' THEN NULL; END;
 IF EXISTS(SELECT 1 FROM push_subscriptions) OR EXISTS(SELECT 1 FROM orders WHERE customer_name='PRUEBA-TMP') THEN RAISE EXCEPTION 'quedó la prueba'; END IF;
END $t$;
NOTIFY pgrst,'reload schema';
