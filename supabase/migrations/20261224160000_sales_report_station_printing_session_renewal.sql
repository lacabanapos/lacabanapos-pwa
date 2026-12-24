-- Ventas desde el celular, impresora por estación (asados) y renovación de sesión.
-- Todo es aditivo: las versiones anteriores del POS y de la PWA siguen funcionando.

-- 1) Renovación deslizante: una cocina o caja en uso no debe quedarse sin sesión
--    a mitad del turno. Solo renueva sesiones aún vigentes, máximo 14 días.
CREATE OR REPLACE FUNCTION public.pos_touch_session(p_token text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $$
BEGIN
  UPDATE public.pos_operator_sessions s
     SET expires_at = now() + interval '12 hours'
    FROM public.profiles p
   WHERE s.token_hash = encode(extensions.digest(coalesce(p_token,''),'sha256'),'hex')
     AND s.expires_at > now()
     AND s.created_at > now() - interval '14 days'
     AND p.id = s.profile_id AND p.active;
  RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.pos_touch_session(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_touch_session(text) TO anon, authenticated;

-- 2) Reporte de ventas por rango (fecha local de Ecuador).
CREATE INDEX IF NOT EXISTS tickets_location_paid_at_idx
  ON public.tickets (location_id, paid_at DESC) WHERE status = 'PAID';

CREATE OR REPLACE FUNCTION public.pos_sales_report(p_token text, p_location_id uuid, p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $$
DECLARE
  v_operator record; v_start timestamptz; v_end timestamptz; v_result jsonb;
BEGIN
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token, p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('ADMIN','OWNER','CAJA') THEN
    RAISE EXCEPTION 'Sesión vencida o no autorizada';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'Rango de fechas inválido';
  END IF;
  v_start := p_from::timestamp AT TIME ZONE 'America/Guayaquil';
  v_end := (p_to + 1)::timestamp AT TIME ZONE 'America/Guayaquil';

  WITH paid AS MATERIALIZED (
    SELECT t.id, t.order_id, t.total_cents, t.paid_at AT TIME ZONE 'America/Guayaquil' AS local_at,
      CASE WHEN t.payment_method IN ('CASH','EFECTIVO') THEN 'CASH'
           WHEN t.payment_method IN ('TRANSFER','TRANSFERENCIA') THEN 'TRANSFER' ELSE 'OTHER' END AS method
    FROM public.tickets t
    WHERE t.location_id = p_location_id AND t.status = 'PAID' AND t.paid_at >= v_start AND t.paid_at < v_end
  ), paid_orders AS MATERIALIZED (
    SELECT order_id, sum(total_cents) AS total_cents FROM paid WHERE order_id IS NOT NULL GROUP BY order_id
  ), refunds AS (
    SELECT coalesce(sum(r.amount_cents),0) AS total, count(*) AS n,
      coalesce(sum(r.amount_cents) FILTER (WHERE r.payment_method = 'CASH'),0) AS cash
    FROM public.pos_refunds r
    WHERE r.location_id = p_location_id AND r.created_at >= v_start AND r.created_at < v_end
  )
  SELECT jsonb_build_object(
    'tickets', (SELECT count(*) FROM paid),
    'gross_cents', (SELECT coalesce(sum(total_cents),0) FROM paid),
    'cash_cents', (SELECT coalesce(sum(total_cents) FILTER (WHERE method='CASH'),0) FROM paid),
    'transfer_cents', (SELECT coalesce(sum(total_cents) FILTER (WHERE method='TRANSFER'),0) FROM paid),
    'refund_cents', (SELECT total FROM refunds), 'refund_count', (SELECT n FROM refunds),
    'expense_cents', (SELECT coalesce(sum(e.amount_cents),0) FROM public.cash_expenses e
       WHERE e.location_id = p_location_id AND e.voided_at IS NULL AND e.created_at >= v_start AND e.created_at < v_end),
    'meal_cents', (SELECT coalesce(sum(m.amount_cents),0) FROM public.meal_service_payments m
       JOIN public.cash_sessions cs ON cs.id = m.cash_session_id
       WHERE cs.location_id = p_location_id AND m.created_at >= v_start AND m.created_at < v_end),
    'extra_cents', (SELECT coalesce(sum((x.value->>'amount_cents')::bigint),0) FROM public.cash_sessions cs,
       LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(cs.counted_detail_json->'additionalSales')='array'
         THEN cs.counted_detail_json->'additionalSales' ELSE '[]'::jsonb END) x
       WHERE cs.location_id = p_location_id AND cs.closed_at >= v_start AND cs.closed_at < v_end),
    'pending', (SELECT jsonb_build_object('count', count(*), 'total_cents', coalesce(sum(t.total_cents),0))
       FROM public.tickets t JOIN public.orders o ON o.id = t.order_id AND o.status <> 'CANCELLED'
       WHERE t.location_id = p_location_id AND t.status = 'PENDING'),
    'cancelled_count', (SELECT count(*) FROM public.orders o WHERE o.location_id = p_location_id
       AND o.status = 'CANCELLED' AND o.created_at >= v_start AND o.created_at < v_end),
    'cancelled', (SELECT coalesce(jsonb_agg(z ORDER BY z.at DESC),'[]'::jsonb) FROM (
       SELECT coalesce(a.created_at, o.updated_at, o.created_at) AS at, coalesce(nullif(o.customer_name,''),'Sin nombre') AS customer_name,
         (SELECT coalesce(sum(oi.quantity::bigint * oi.unit_price_cents),0) FROM public.order_items oi WHERE oi.order_id = o.id) AS total_cents,
         coalesce(a.payload->>'previous_status' IN ('READY','SERVED'), false) AS delivered, a.payload->>'reason' AS reason, p.username AS by
       FROM public.orders o
       LEFT JOIN LATERAL (SELECT e.* FROM public.audit_events e WHERE e.entity_id = o.id AND e.action = 'UNPAID_ORDER_CANCELLED' ORDER BY e.created_at DESC LIMIT 1) a ON true
       LEFT JOIN public.profiles p ON p.id = a.actor_id
       WHERE o.location_id = p_location_id AND o.status = 'CANCELLED' AND o.created_at >= v_start AND o.created_at < v_end
       ORDER BY 1 DESC LIMIT 60) z),
    'days', (SELECT coalesce(jsonb_agg(jsonb_build_object('date', d, 'tickets', n, 'total_cents', c) ORDER BY d),'[]'::jsonb)
       FROM (SELECT local_at::date d, count(*) n, sum(total_cents) c FROM paid GROUP BY 1) z),
    'hours', (SELECT coalesce(jsonb_agg(jsonb_build_object('hour', h, 'tickets', n, 'total_cents', c) ORDER BY h),'[]'::jsonb)
       FROM (SELECT extract(hour FROM local_at)::int h, count(*) n, sum(total_cents) c FROM paid GROUP BY 1) z),
    'products', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', name, 'quantity', q, 'total_cents', c) ORDER BY c DESC, name),'[]'::jsonb)
       FROM (SELECT oi.product_name AS name, sum(oi.quantity) q, sum(oi.quantity::bigint * oi.unit_price_cents) c
             FROM paid_orders po JOIN public.order_items oi ON oi.order_id = po.order_id
             GROUP BY 1 ORDER BY 3 DESC LIMIT 40) z),
    'waiters', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', name, 'orders', n, 'total_cents', c) ORDER BY c DESC),'[]'::jsonb)
       FROM (SELECT coalesce(nullif(o.waiter_name,''),'Sin nombre') AS name, count(*) n, sum(po.total_cents) c
             FROM paid_orders po JOIN public.orders o ON o.id = po.order_id GROUP BY 1) z),
    'open_session', (SELECT jsonb_build_object('opened_at', cs.opened_at, 'shift', cs.shift, 'opened_by', p.username,
         'opening_cents', cs.opening_cents, 'cash_sales_cents', cs.cash_sales_cents,
         'transfer_sales_cents', cs.transfer_sales_cents, 'expenses_cents', cs.expenses_cents,
         'cash_refunds_cents', cs.cash_refunds_cents,
         'expected_cash_cents', cs.opening_cents + cs.cash_sales_cents - cs.expenses_cents - cs.cash_refunds_cents)
       FROM public.cash_sessions cs LEFT JOIN public.profiles p ON p.id = cs.opened_by
       WHERE cs.location_id = p_location_id AND cs.status = 'OPEN' ORDER BY cs.opened_at DESC LIMIT 1),
    'generated_at', now()
  ) INTO v_result;
  RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.pos_sales_report(text, uuid, date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_sales_report(text, uuid, date, date) TO anon, authenticated;

-- 3) Lista completa de ventas del rango, paginada y con búsqueda.
CREATE OR REPLACE FUNCTION public.pos_sales_tickets(
  p_token text, p_location_id uuid, p_from date, p_to date,
  p_search text DEFAULT '', p_method text DEFAULT 'ALL', p_offset integer DEFAULT 0, p_limit integer DEFAULT 40)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $$
DECLARE
  v_operator record; v_start timestamptz; v_end timestamptz; v_result jsonb;
  v_search text := lower(trim(coalesce(p_search,'')));
  v_limit integer := greatest(1, least(coalesce(p_limit,40), 100));
BEGIN
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token, p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('ADMIN','OWNER','CAJA') THEN
    RAISE EXCEPTION 'Sesión vencida o no autorizada';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'Rango de fechas inválido';
  END IF;
  v_start := p_from::timestamp AT TIME ZONE 'America/Guayaquil';
  v_end := (p_to + 1)::timestamp AT TIME ZONE 'America/Guayaquil';

  WITH matches AS (
    SELECT t.id, t.order_id, t.code, t.payment_method, t.total_cents, t.paid_at, t.split_account_index,
      coalesce(nullif(o.customer_name,''),'Para llevar') AS customer_name,
      coalesce(o.waiter_name,'') AS waiter_name, coalesce(p.username,'') AS cashier
    FROM public.tickets t
    LEFT JOIN public.orders o ON o.id = t.order_id
    LEFT JOIN public.profiles p ON p.id = t.cashier_id
    WHERE t.location_id = p_location_id AND t.status = 'PAID' AND t.paid_at >= v_start AND t.paid_at < v_end
      AND (coalesce(p_method,'ALL') = 'ALL' OR t.payment_method = p_method)
      AND (v_search = '' OR position(v_search IN lower(t.code || ' ' || coalesce(o.customer_name,'') || ' '
        || coalesce(o.waiter_name,'') || ' ' || coalesce(p.username,''))) > 0)
  ), page AS (
    SELECT * FROM matches ORDER BY paid_at DESC, id OFFSET greatest(0, coalesce(p_offset,0)) LIMIT v_limit
  )
  SELECT jsonb_build_object(
    'total', (SELECT count(*) FROM matches),
    'total_cents', (SELECT coalesce(sum(total_cents),0) FROM matches),
    'rows', coalesce((SELECT jsonb_agg(jsonb_build_object(
      'id', pg.id, 'code', pg.code, 'payment_method', pg.payment_method, 'total_cents', pg.total_cents,
      'paid_at', pg.paid_at, 'customer_name', pg.customer_name, 'waiter_name', pg.waiter_name, 'cashier', pg.cashier,
      'refund_reason', (SELECT coalesce(r.reason,'') FROM public.pos_refunds r WHERE r.ticket_id = pg.id LIMIT 1),
      'items', coalesce(
        (SELECT jsonb_agg(jsonb_build_object('name', ti.product_name, 'quantity', ti.quantity, 'total_cents', round(ti.total_price*100)::int) ORDER BY ti.id)
           FROM public.ticket_items ti WHERE ti.ticket_id = pg.id),
        (SELECT jsonb_agg(jsonb_build_object('name', oi.product_name, 'quantity', oi.quantity, 'total_cents', oi.quantity * oi.unit_price_cents, 'notes', oi.notes) ORDER BY oi.created_at)
           FROM public.order_items oi WHERE oi.order_id = pg.order_id), '[]'::jsonb)
    ) ORDER BY pg.paid_at DESC, pg.id) FROM page pg), '[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.pos_sales_tickets(text, uuid, date, date, text, text, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_sales_tickets(text, uuid, date, date, text, text, integer, integer) TO anon, authenticated;

-- 4) Impresora por estación. El registro evita comandas repetidas aunque el POS
--    se reinicie, y permite reintentar cuando la impresora estuvo apagada.
CREATE TABLE IF NOT EXISTS public.station_print_log (
  order_item_id uuid NOT NULL REFERENCES public.order_items(id) ON DELETE CASCADE,
  station text NOT NULL,
  location_id uuid NOT NULL REFERENCES public.locations(id) ON DELETE CASCADE,
  printed_quantity integer NOT NULL CHECK (printed_quantity > 0),
  printed_at timestamptz NOT NULL DEFAULT now(),
  printed_by uuid,
  void_printed_at timestamptz,
  PRIMARY KEY (order_item_id, station)
);
CREATE INDEX IF NOT EXISTS station_print_log_location_idx ON public.station_print_log (location_id, printed_at DESC);
ALTER TABLE public.station_print_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.station_print_log FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.pos_station_queue(
  p_token text, p_location_id uuid, p_station text, p_category_ids uuid[], p_since timestamptz)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $$
DECLARE v_operator record; v_since timestamptz; v_result jsonb;
BEGIN
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token, p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('CAJA','ADMIN','OWNER','COCINA','ASADOR') THEN
    RAISE EXCEPTION 'Sesión vencida o no autorizada';
  END IF;
  IF coalesce(trim(p_station),'') = '' OR coalesce(array_length(p_category_ids,1),0) = 0 THEN RETURN '[]'::jsonb; END IF;
  v_since := greatest(coalesce(p_since, now()), now() - interval '4 hours');

  WITH station_products AS (
    SELECT p.id, lower(trim(p.name)) AS name FROM public.products p
    WHERE p.location_id = p_location_id AND p.category_id = ANY(p_category_ids)
  ), lines AS (
    SELECT o.id AS order_id, o.customer_name, o.waiter_name, o.notes AS order_notes, o.created_at AS order_created_at,
      oi.id AS item_id, oi.product_name, oi.notes, oi.created_at,
      oi.quantity - coalesce(l.printed_quantity,0) AS quantity,
      CASE WHEN o.status = 'CANCELLED' THEN 'VOID'
           WHEN EXISTS (SELECT 1 FROM public.station_print_log l2 JOIN public.order_items oi2 ON oi2.id = l2.order_item_id
                         WHERE oi2.order_id = o.id AND l2.station = p_station) THEN 'ADD'
           ELSE 'NEW' END AS kind,
      l.printed_quantity
    FROM public.orders o
    JOIN public.order_items oi ON oi.order_id = o.id
    LEFT JOIN public.station_print_log l ON l.order_item_id = oi.id AND l.station = p_station
    WHERE o.location_id = p_location_id
      AND o.created_at >= now() - interval '24 hours'
      AND (oi.product_id IN (SELECT id FROM station_products)
           OR (oi.product_id IS NULL AND lower(trim(oi.product_name)) IN (SELECT name FROM station_products)))
      AND (
        (o.status <> 'CANCELLED' AND oi.created_at >= v_since AND oi.prep_status IN ('RECEIVED','PREPARING')
          AND oi.quantity > coalesce(l.printed_quantity,0))
        OR (o.status = 'CANCELLED' AND l.order_item_id IS NOT NULL AND l.void_printed_at IS NULL AND l.printed_at >= v_since)
      )
  ), jobs AS (
    SELECT order_id, kind, min(customer_name) customer_name, min(waiter_name) waiter_name, min(order_notes) notes,
      min(order_created_at) created_at, min(lines.created_at) first_line,
      jsonb_agg(jsonb_build_object('id', item_id, 'name', product_name, 'notes', coalesce(lines.notes,''),
        'quantity', CASE WHEN kind = 'VOID' THEN printed_quantity ELSE quantity END) ORDER BY lines.created_at, product_name) items
    FROM lines GROUP BY order_id, kind
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('order_id', j.order_id, 'kind', j.kind,
      'ticket_code', (SELECT t.code FROM public.tickets t WHERE t.order_id = j.order_id ORDER BY t.created_at LIMIT 1),
      'customer_name', j.customer_name, 'waiter_name', j.waiter_name, 'notes', coalesce(j.notes,''),
      'created_at', j.created_at, 'items', j.items) ORDER BY j.first_line), '[]'::jsonb)
    INTO v_result FROM jobs j;
  RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.pos_station_queue(text, uuid, text, uuid[], timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_station_queue(text, uuid, text, uuid[], timestamptz) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.pos_station_mark(
  p_token text, p_location_id uuid, p_station text, p_kind text, p_items jsonb)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $$
DECLARE v_operator record; v_count integer;
BEGIN
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token, p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('CAJA','ADMIN','OWNER','COCINA','ASADOR') THEN
    RAISE EXCEPTION 'Sesión vencida o no autorizada';
  END IF;
  IF coalesce(trim(p_station),'') = '' OR p_kind NOT IN ('NEW','ADD','VOID')
     OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Comanda inválida';
  END IF;
  IF p_kind = 'VOID' THEN
    UPDATE public.station_print_log l SET void_printed_at = now()
     WHERE l.station = p_station AND l.location_id = p_location_id
       AND l.order_item_id IN (SELECT (x->>'id')::uuid FROM jsonb_array_elements(p_items) x);
  ELSE
    INSERT INTO public.station_print_log AS l (order_item_id, station, location_id, printed_quantity, printed_by)
    SELECT oi.id, p_station, p_location_id, least(oi.quantity, (x->>'quantity')::integer), v_operator.user_id
      FROM jsonb_array_elements(p_items) x
      JOIN public.order_items oi ON oi.id = (x->>'id')::uuid
      JOIN public.orders o ON o.id = oi.order_id AND o.location_id = p_location_id
     WHERE (x->>'quantity')::integer > 0
    ON CONFLICT (order_item_id, station) DO UPDATE
      SET printed_quantity = l.printed_quantity + excluded.printed_quantity, printed_at = now(), printed_by = excluded.printed_by;
  END IF;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.pos_station_mark(text, uuid, text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_station_mark(text, uuid, text, text, jsonb) TO anon, authenticated;
