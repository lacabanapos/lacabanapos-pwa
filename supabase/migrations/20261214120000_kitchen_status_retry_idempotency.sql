-- Make repeated kitchen taps/network retries safe. A successful first request
-- may reach the database even when the client does not receive its response.
-- Repeating that same transition must not be treated as a new invalid step or
-- consume recipe stock a second time.
CREATE OR REPLACE FUNCTION public.pos_update_order_status(p_token text,p_order_id uuid,p_status text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions, pg_temp AS $function$
DECLARE
  v_order public.orders%rowtype;
  v_operator record;
  v_next text;
  v_line record;
  v_component record;
  v_needed numeric;
  v_cost integer;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pedido no encontrado'; END IF;
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token,v_order.location_id);
  IF v_operator.user_id IS NULL THEN RAISE EXCEPTION 'Sesión vencida o no autorizada'; END IF;

  IF v_operator.user_role IN ('COCINA','ASADOR') THEN
    -- Permit a retry only when it is exactly the state already committed.
    IF p_status = v_order.status AND p_status IN ('PREPARING','READY') THEN
      RETURN jsonb_build_object('success',true,'status',v_order.status,'already_applied',true);
    END IF;
    v_next:=CASE v_order.status WHEN 'RECEIVED' THEN 'PREPARING' WHEN 'PREPARING' THEN 'READY' ELSE NULL END;
    IF p_status IS DISTINCT FROM v_next THEN RAISE EXCEPTION 'Transición de cocina inválida'; END IF;
  ELSIF v_operator.user_role='MESERO' THEN
    IF v_order.waiter_id<>v_operator.user_id THEN RAISE EXCEPTION 'Solo puedes marcar como servido tu pedido'; END IF;
    IF p_status='SERVED' AND v_order.status='SERVED' THEN
      RETURN jsonb_build_object('success',true,'status',v_order.status,'already_applied',true);
    END IF;
    IF v_order.status<>'READY' OR p_status<>'SERVED' THEN RAISE EXCEPTION 'Solo puedes marcar como servido tu pedido que ya está listo'; END IF;
  ELSIF v_operator.user_role IN ('ADMIN','OWNER','CAJA') THEN
    IF p_status NOT IN ('RECEIVED','PREPARING','READY','SERVED') THEN RAISE EXCEPTION 'Estado inválido'; END IF;
    IF p_status=v_order.status THEN
      RETURN jsonb_build_object('success',true,'status',v_order.status,'already_applied',true);
    END IF;
    IF p_status='SERVED' AND v_order.status<>'READY' THEN RAISE EXCEPTION 'Solo se puede servir un pedido que ya está listo'; END IF;
  ELSE
    RAISE EXCEPTION 'Este usuario no puede cambiar el estado';
  END IF;

  -- Inventory is consumed only on the first RECEIVED -> PREPARING transition.
  IF p_status='PREPARING' AND v_order.status='RECEIVED' THEN
    FOR v_line IN SELECT oi.id,oi.product_id,oi.quantity FROM public.order_items oi WHERE oi.order_id=p_order_id AND oi.prep_status='RECEIVED' ORDER BY oi.id LOOP
      FOR v_component IN
        SELECT rl.inventory_item_id,rl.quantity_per_product,i.name,i.average_cost_cents
        FROM public.inventory_recipes r JOIN public.inventory_recipe_lines rl ON rl.recipe_id=r.id
        JOIN public.inventory_items i ON i.id=rl.inventory_item_id
        WHERE r.location_id=v_order.location_id AND r.product_id=v_line.product_id AND r.active AND i.active
        ORDER BY rl.inventory_item_id
      LOOP
        v_needed:=v_component.quantity_per_product*v_line.quantity;
        UPDATE public.inventory_items SET stock_on_hand=stock_on_hand-v_needed,updated_at=now()
        WHERE id=v_component.inventory_item_id AND location_id=v_order.location_id AND stock_on_hand>=v_needed;
        IF NOT FOUND THEN RAISE EXCEPTION 'Existencia insuficiente de % para preparar el pedido',v_component.name; END IF;
        v_cost:=round(v_needed*v_component.average_cost_cents)::integer;
        INSERT INTO public.inventory_movements(operation_id,business_id,location_id,inventory_item_id,actor_id,movement_type,quantity_delta,value_cents,reason,order_id,order_item_id)
        VALUES(v_line.id,v_order.business_id,v_order.location_id,v_component.inventory_item_id,v_operator.user_id,'CONSUMPTION',-v_needed,v_cost,'Consumo de receta',p_order_id,v_line.id);
      END LOOP;
    END LOOP;
  END IF;
  UPDATE public.order_items SET prep_status=p_status WHERE order_id=p_order_id AND prep_status=v_order.status;
  UPDATE public.orders SET status=p_status,updated_at=now() WHERE id=p_order_id;
  RETURN jsonb_build_object('success',true,'status',p_status,'already_applied',false);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_update_order_status(text,uuid,text) FROM public;
GRANT EXECUTE ON FUNCTION public.pos_update_order_status(text,uuid,text) TO anon, authenticated;
