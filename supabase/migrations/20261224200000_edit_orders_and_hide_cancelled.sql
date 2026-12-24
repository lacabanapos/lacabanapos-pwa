-- 1) Editar un pedido sin cobrar, sin anularlo.  2) Quitar de la lista los pedidos anulados (quedan archivados).
SET LOCAL lock_timeout = '4s';

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS kitchen_changes jsonb,
  ADD COLUMN IF NOT EXISTS removed_at timestamptz,
  ADD COLUMN IF NOT EXISTS removed_by uuid;

-- Lo que el asador ya tenía impreso y dejó de ir en el pedido.
CREATE TABLE IF NOT EXISTS public.station_void_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  location_id uuid NOT NULL REFERENCES public.locations(id) ON DELETE CASCADE,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  station text NOT NULL,
  product_name text NOT NULL,
  notes text NOT NULL DEFAULT '',
  quantity integer NOT NULL CHECK (quantity > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  printed_at timestamptz
);
CREATE INDEX IF NOT EXISTS station_void_items_pending ON public.station_void_items(location_id, station, created_at) WHERE printed_at IS NULL;
CREATE INDEX IF NOT EXISTS station_void_items_order ON public.station_void_items(order_id);
ALTER TABLE public.station_void_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.station_void_items FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.pos_edit_order(p_token text, p_order_id uuid, p_operation_id uuid, p_changes jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE
  v_order public.orders%rowtype; v_operator record; v_done public.order_item_addition_requests%rowtype;
  v_item public.order_items%rowtype; v_product public.products%rowtype; v_log record;
  v_change jsonb; v_qty integer; v_note text; v_status text; v_total bigint; v_result jsonb;
  v_changes jsonb := '[]'::jsonb; v_audit jsonb := '[]'::jsonb; v_added boolean := false; v_extra integer;
BEGIN
  IF p_operation_id IS NULL OR p_changes IS NULL OR jsonb_typeof(p_changes) <> 'array' OR jsonb_array_length(p_changes) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'No hay cambios para guardar';
  END IF;
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pedido no encontrado'; END IF;
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token, v_order.location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('MESERO','CAJA','ADMIN','OWNER') THEN
    RAISE EXCEPTION 'Sesión vencida o sin permiso para editar pedidos';
  END IF;
  IF v_operator.user_role = 'MESERO' AND v_order.waiter_id <> v_operator.user_id THEN RAISE EXCEPTION 'Solo puedes editar tus propios pedidos'; END IF;

  -- Un reintento por mala conexión devuelve lo ya guardado, sin repetir los cambios.
  SELECT * INTO v_done FROM public.order_item_addition_requests WHERE operation_id = p_operation_id;
  IF FOUND THEN
    IF v_done.order_id <> p_order_id OR v_done.actor_id <> v_operator.user_id THEN RAISE EXCEPTION 'Identificador de operación ya utilizado'; END IF;
    RETURN v_done.result;
  END IF;

  IF v_order.status NOT IN ('RECEIVED','PREPARING','READY','SERVED') THEN RAISE EXCEPTION 'Ese pedido está anulado y no se puede editar'; END IF;
  IF EXISTS (SELECT 1 FROM public.tickets WHERE order_id = v_order.id AND status = 'PAID') THEN RAISE EXCEPTION 'Ese pedido ya fue cobrado y no se puede editar'; END IF;
  PERFORM 1 FROM public.tickets WHERE order_id = v_order.id AND status = 'PENDING' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Ese pedido no tiene una cuenta pendiente'; END IF;

  FOR v_change IN SELECT value FROM jsonb_array_elements(p_changes) LOOP
    IF jsonb_typeof(v_change) <> 'object' THEN RAISE EXCEPTION 'Cambio inválido'; END IF;
    v_qty := (v_change->>'quantity')::integer;
    v_note := left(trim(coalesce(v_change->>'notes','')), 500);
    IF v_qty IS NULL OR v_qty NOT BETWEEN 0 AND 100 THEN RAISE EXCEPTION 'Cantidad inválida'; END IF;

    IF nullif(v_change->>'order_item_id','') IS NULL THEN
      IF v_qty = 0 THEN CONTINUE; END IF;
      SELECT * INTO v_product FROM public.products WHERE id = (v_change->>'product_id')::uuid
        AND location_id = v_order.location_id AND business_id = v_order.business_id AND active FOR SHARE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Producto no disponible en esta sucursal'; END IF;
      INSERT INTO public.order_items(order_id,product_id,product_name,quantity,unit_price_cents,notes,prep_status)
        VALUES(v_order.id,v_product.id,v_product.name,v_qty,v_product.price_cents,v_note,'RECEIVED');
      v_added := true;
      v_audit := v_audit || jsonb_build_object('product', v_product.name, 'from', 0, 'to', v_qty, 'unit_price_cents', v_product.price_cents);
      CONTINUE;
    END IF;

    SELECT * INTO v_item FROM public.order_items WHERE id = (v_change->>'order_item_id')::uuid AND order_id = v_order.id FOR UPDATE;
    IF NOT FOUND OR v_item.quantity IS DISTINCT FROM coalesce((v_change->>'was')::integer, v_item.quantity) THEN
      RAISE EXCEPTION 'El pedido cambió mientras lo editabas. Vuelve a abrirlo y revisa.';
    END IF;
    IF NOT (v_change ? 'notes') THEN v_note := coalesce(v_item.notes,''); END IF;
    IF v_qty = v_item.quantity AND v_note = coalesce(v_item.notes,'') THEN CONTINUE; END IF;
    IF v_operator.user_role = 'MESERO' AND v_item.prep_status IN ('READY','SERVED') AND v_qty < v_item.quantity THEN
      RAISE EXCEPTION '% ya salió de cocina. Pide en caja que lo corrijan.', v_item.product_name;
    END IF;

    -- Lo que aumenta de algo que cocina ya empezó entra como producto nuevo, para que lo preparen.
    v_extra := 0;
    IF v_qty > v_item.quantity AND v_item.prep_status <> 'RECEIVED' THEN
      v_extra := v_qty - v_item.quantity;
      INSERT INTO public.order_items(order_id,product_id,product_name,quantity,unit_price_cents,notes,prep_status)
        VALUES(v_order.id,v_item.product_id,v_item.product_name,v_extra,v_item.unit_price_cents,v_note,'RECEIVED');
      v_added := true;
    END IF;

    FOR v_log IN SELECT * FROM public.station_print_log l WHERE l.order_item_id = v_item.id LOOP
      IF v_qty > 0 AND v_note <> coalesce(v_item.notes,'') THEN
        -- Cambió el detalle: se anula lo impreso y sale otra vez con la nota nueva.
        INSERT INTO public.station_void_items(location_id,order_id,station,product_name,notes,quantity)
          VALUES(v_order.location_id,v_order.id,v_log.station,v_item.product_name,coalesce(v_item.notes,''),v_log.printed_quantity);
        DELETE FROM public.station_print_log l WHERE l.order_item_id = v_item.id AND l.station = v_log.station;
      ELSIF v_log.printed_quantity > v_qty THEN
        INSERT INTO public.station_void_items(location_id,order_id,station,product_name,notes,quantity)
          VALUES(v_order.location_id,v_order.id,v_log.station,v_item.product_name,coalesce(v_item.notes,''),v_log.printed_quantity - v_qty);
        IF v_qty > 0 THEN
          UPDATE public.station_print_log l SET printed_quantity = v_qty WHERE l.order_item_id = v_item.id AND l.station = v_log.station;
        END IF;
      END IF;
    END LOOP;

    IF v_qty = 0 THEN
      IF EXISTS (SELECT 1 FROM public.inventory_movements m WHERE m.order_item_id = v_item.id) THEN
        UPDATE public.inventory_movements SET order_item_id = NULL WHERE order_item_id = v_item.id;
      END IF;
      DELETE FROM public.order_items WHERE id = v_item.id;
      v_changes := v_changes || to_jsonb('Ya no va: ' || v_item.quantity || ' × ' || v_item.product_name);
    ELSE
      UPDATE public.order_items SET quantity = v_qty - v_extra, notes = v_note WHERE id = v_item.id;
      IF v_qty <> v_item.quantity AND v_extra = 0 THEN
        v_changes := v_changes || to_jsonb(v_item.product_name || ': ahora ' || v_qty || ' (antes ' || v_item.quantity || ')');
      END IF;
      IF v_note <> coalesce(v_item.notes,'') THEN
        v_changes := v_changes || to_jsonb(v_item.product_name || ': cambió el detalle');
      END IF;
    END IF;
    v_audit := v_audit || jsonb_build_object('product', v_item.product_name, 'from', v_item.quantity, 'to', v_qty,
      'unit_price_cents', v_item.unit_price_cents, 'stage', v_item.prep_status, 'note_from', coalesce(v_item.notes,''), 'note_to', v_note);
  END LOOP;

  IF jsonb_array_length(v_audit) = 0 THEN RAISE EXCEPTION 'No hay cambios para guardar'; END IF;
  SELECT coalesce(sum(oi.unit_price_cents::bigint * oi.quantity),0) INTO v_total FROM public.order_items oi WHERE oi.order_id = v_order.id;
  IF NOT EXISTS (SELECT 1 FROM public.order_items oi WHERE oi.order_id = v_order.id) THEN RAISE EXCEPTION 'El pedido no puede quedar vacío. Si ya no lo quieren, anúlalo.'; END IF;
  IF v_total > 2147483647 THEN RAISE EXCEPTION 'Total excede el límite permitido'; END IF;

  v_status := v_order.status;
  IF v_added THEN v_status := 'RECEIVED';
  ELSIF v_order.status IN ('RECEIVED','PREPARING') AND NOT EXISTS (SELECT 1 FROM public.order_items oi WHERE oi.order_id = v_order.id AND oi.prep_status = v_order.status) THEN
    -- Se quitó lo único que faltaba: el pedido vuelve a la etapa de lo que queda.
    SELECT CASE min(CASE oi.prep_status WHEN 'RECEIVED' THEN 1 WHEN 'PREPARING' THEN 2 WHEN 'READY' THEN 3 ELSE 4 END)
      WHEN 1 THEN 'RECEIVED' WHEN 2 THEN 'PREPARING' WHEN 3 THEN 'READY' ELSE 'SERVED' END
      INTO v_status FROM public.order_items oi WHERE oi.order_id = v_order.id;
  END IF;
  UPDATE public.orders SET status = v_status, updated_at = now(),
    kitchen_changes = CASE WHEN v_status IN ('RECEIVED','PREPARING') THEN nullif(coalesce(kitchen_changes,'[]'::jsonb) || v_changes, '[]'::jsonb) END
    WHERE id = v_order.id;
  UPDATE public.tickets SET total_cents = v_total::integer WHERE order_id = v_order.id AND status = 'PENDING';
  INSERT INTO public.audit_events(actor_id,entity_type,entity_id,action,payload)
    VALUES(v_operator.user_id,'order',v_order.id,'ORDER_EDITED',jsonb_build_object('location_id',v_order.location_id,'previous_status',v_order.status,'total_cents',v_total,'changes',v_audit));

  v_result := jsonb_build_object('order_id', v_order.id, 'status', v_status, 'total_cents', v_total);
  INSERT INTO public.order_item_addition_requests(operation_id,order_id,actor_id,result) VALUES(p_operation_id,v_order.id,v_operator.user_id,v_result);
  RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.pos_edit_order(text,uuid,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_edit_order(text,uuid,uuid,jsonb) TO anon, authenticated;

CREATE FUNCTION public.pos_set_cancelled_order_removed(p_token text, p_order_id uuid, p_removed boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v_order public.orders%rowtype; v_operator record;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND OR p_removed IS NULL THEN RAISE EXCEPTION 'Pedido no encontrado'; END IF;
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token, v_order.location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('CAJA','ADMIN','OWNER') THEN RAISE EXCEPTION 'Sesión vencida o sin permiso para eliminar anulados'; END IF;
  IF v_order.status <> 'CANCELLED' OR EXISTS (SELECT 1 FROM public.tickets WHERE order_id = v_order.id AND status = 'PAID') THEN
    RAISE EXCEPTION 'Solo se pueden eliminar pedidos anulados';
  END IF;
  IF (v_order.removed_at IS NOT NULL) = p_removed THEN RETURN p_removed; END IF;
  UPDATE public.orders SET removed_at = CASE WHEN p_removed THEN now() END, removed_by = CASE WHEN p_removed THEN v_operator.user_id END WHERE id = v_order.id;
  INSERT INTO public.audit_events(actor_id,entity_type,entity_id,action,payload)
    VALUES(v_operator.user_id,'order',v_order.id,CASE WHEN p_removed THEN 'CANCELLED_ORDER_REMOVED' ELSE 'CANCELLED_ORDER_RESTORED' END,jsonb_build_object('location_id',v_order.location_id));
  RETURN p_removed;
END $$;
REVOKE ALL ON FUNCTION public.pos_set_cancelled_order_removed(text,uuid,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_set_cancelled_order_removed(text,uuid,boolean) TO anon, authenticated;

-- 3) Consultas existentes: se ajusta solo lo necesario y se detiene si alguna cambió.
CREATE FUNCTION pg_temp.patch(p_fn regprocedure, VARIADIC p_pairs text[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d text := pg_get_functiondef(p_fn); i integer := 1;
BEGIN
  WHILE i < array_length(p_pairs,1) LOOP
    IF position(p_pairs[i] IN d) = 0 THEN RAISE EXCEPTION '% cambió: revisar antes de aplicar (%)', p_fn, left(p_pairs[i],60); END IF;
    d := replace(d, p_pairs[i], p_pairs[i+1]); i := i + 2;
  END LOOP;
  EXECUTE d;
END $$;

SELECT pg_temp.patch('public.pos_update_order_status(text,uuid,text)',
  'UPDATE public.orders SET status=p_status,updated_at=now() WHERE id=p_order_id;',
  'UPDATE public.orders SET status=p_status,updated_at=now(),kitchen_changes=NULL WHERE id=p_order_id;');
SELECT pg_temp.patch('public.pos_get_orders(text,uuid,text)',
  'o.business_id,o.location_id,o.waiter_name,', 'o.business_id,o.location_id,o.waiter_name,o.kitchen_changes,',
  'p_scope=''MINE_HISTORY''
        OR (p_scope IN', '(p_scope=''MINE_HISTORY'' AND o.removed_at IS NULL)
        OR (p_scope IN');
SELECT pg_temp.patch('public.pos_station_queue(text,uuid,text,uuid[],timestamptz)',
  'RETURN v_result;', 'RETURN (SELECT coalesce(jsonb_agg(x.job ORDER BY x.at),''[]''::jsonb) FROM (
      SELECT jsonb_build_object(''order_id'', o.id, ''kind'', ''VOID'', ''partial'', true,
        ''ticket_code'', (SELECT t.code FROM public.tickets t WHERE t.order_id = o.id ORDER BY t.created_at LIMIT 1),
        ''customer_name'', o.customer_name, ''waiter_name'', o.waiter_name, ''notes'', '''', ''created_at'', o.created_at,
        ''items'', jsonb_agg(jsonb_build_object(''id'', s.id, ''name'', s.product_name, ''notes'', s.notes, ''quantity'', s.quantity) ORDER BY s.created_at)) AS job, min(s.created_at) AS at
      FROM public.station_void_items s JOIN public.orders o ON o.id = s.order_id
      WHERE s.location_id = p_location_id AND s.station = p_station AND s.printed_at IS NULL AND s.created_at >= v_since
      GROUP BY o.id) x) || v_result;');
SELECT pg_temp.patch('public.pos_station_mark(text,uuid,text,text,jsonb)',
  'IF p_kind = ''VOID'' THEN', 'IF p_kind = ''VOID'' THEN
    UPDATE public.station_void_items s SET printed_at = now()
     WHERE s.station = p_station AND s.location_id = p_location_id AND s.printed_at IS NULL
       AND s.id IN (SELECT (x->>''id'')::uuid FROM jsonb_array_elements(p_items) x);');
SELECT pg_temp.patch('public.pos_sales_report(text,uuid,date,date)',
  'AND o.status = ''CANCELLED'' AND o.created_at >= v_start AND o.created_at < v_end),', 'AND o.status = ''CANCELLED'' AND o.removed_at IS NULL AND o.created_at >= v_start AND o.created_at < v_end),',
  'a.payload->>''reason'' AS reason, p.username AS by', 'a.payload->>''reason'' AS reason, p.username AS by, o.id, o.removed_at, (SELECT rp.username FROM public.profiles rp WHERE rp.id = o.removed_by) AS removed_by',
  'ORDER BY 1 DESC LIMIT 60) z),', 'ORDER BY 1 DESC LIMIT 200) z),');

DO $$
DECLARE d text := pg_get_functiondef('public.pos_get_sales_history(text,uuid,integer)'::regprocedure);
BEGIN
  IF position('cash_session_id uuid, items jsonb)' IN d) = 0 OR position('      ''[]''::jsonb)
  FROM public.tickets t' IN d) = 0 THEN RAISE EXCEPTION 'pos_get_sales_history cambió'; END IF;
  d := replace(d, 'cash_session_id uuid, items jsonb)', 'cash_session_id uuid, items jsonb, removed_at timestamptz, removed_by text)');
  d := replace(d, '      ''[]''::jsonb)
  FROM public.tickets t', '      ''[]''::jsonb), o.removed_at, (SELECT rp.username FROM public.profiles rp WHERE rp.id=o.removed_by)
  FROM public.tickets t');
  DROP FUNCTION public.pos_get_sales_history(text,uuid,integer);
  EXECUTE d;
END $$;
REVOKE ALL ON FUNCTION public.pos_get_sales_history(text,uuid,integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_get_sales_history(text,uuid,integer) TO anon, authenticated, service_role;
NOTIFY pgrst, 'reload schema';
