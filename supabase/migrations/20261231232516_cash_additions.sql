SET LOCAL lock_timeout='4s';
-- Dinero que entra a la caja después de abrirla (por ejemplo, monedas para dar vuelto).
-- Se suma al fondo, así que todas las cuentas de siempre lo consideran sin cambiarlas.
ALTER TABLE public.cash_movements ADD COLUMN voided_at timestamptz;
CREATE INDEX cash_movements_session ON public.cash_movements(cash_session_id);

CREATE FUNCTION public.pos_save_cash_addition(p_token text,p_location_id uuid,p_session_id uuid,p_id uuid,p_amount_cents integer,p_note text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v_operator record; v_session cash_sessions%rowtype; v_old cash_movements%rowtype; v_before integer:=0; v_delta integer; v_note text:=left(trim(coalesce(p_note,'')),200);
BEGIN
  SELECT * INTO v_operator FROM pos_operator_for_token(p_token,p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('ADMIN','OWNER','CAJA') THEN RAISE EXCEPTION 'Sesión vencida o sin permiso para la caja'; END IF;
  IF p_id IS NULL OR p_amount_cents IS NULL OR p_amount_cents<0 OR p_amount_cents>10000000 THEN RAISE EXCEPTION 'Monto inválido'; END IF;
  IF length(v_note)<3 THEN RAISE EXCEPTION 'Escribe de dónde viene el dinero'; END IF;
  SELECT * INTO v_session FROM cash_sessions WHERE id=p_session_id AND location_id=p_location_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'No se encontró esa caja'; END IF;
  SELECT * INTO v_old FROM cash_movements WHERE id=p_id;
  IF FOUND THEN
    IF v_old.cash_session_id<>v_session.id OR v_old.type<>'INCOME' THEN RAISE EXCEPTION 'Ese registro pertenece a otra caja'; END IF;
    IF v_old.voided_at IS NULL THEN v_before:=v_old.amount_cents; END IF;
  ELSIF p_amount_cents=0 THEN RAISE EXCEPTION 'Escribe cuánto dinero entró'; END IF;
  v_delta:=p_amount_cents-v_before;
  IF v_delta<>0 THEN
    IF v_session.opening_cents+v_delta<0 THEN RAISE EXCEPTION 'El fondo no puede quedar en negativo'; END IF;
    IF v_old.id IS NULL THEN INSERT INTO cash_movements(id,cash_session_id,created_by,type,amount_cents,reason) VALUES(p_id,v_session.id,v_operator.user_id,'INCOME',p_amount_cents,v_note);
    ELSIF p_amount_cents=0 THEN UPDATE cash_movements SET voided_at=now() WHERE id=p_id;
    ELSE UPDATE cash_movements SET amount_cents=p_amount_cents,reason=v_note,voided_at=NULL WHERE id=p_id; END IF;
    UPDATE cash_sessions SET opening_cents=opening_cents+v_delta, difference_cents=CASE WHEN status='CLOSED' THEN difference_cents-v_delta ELSE difference_cents END WHERE id=v_session.id;
    INSERT INTO private.cash_money_audit(location_id,cash_session_id,entity_type,entity_id,action,previous_data,new_data,delta_cents,reason,actor_id)
      VALUES(p_location_id,v_session.id,'cash_session',v_session.id,'CASH_ADDITION_SAVED',jsonb_build_object('amount_cents',v_before,'difference_cents',v_session.difference_cents),
        jsonb_build_object('amount_cents',p_amount_cents,'difference_cents',CASE WHEN v_session.status='CLOSED' THEN v_session.difference_cents-v_delta END),v_delta,v_note,v_operator.user_id);
  END IF;
  RETURN jsonb_build_object('id',p_id,'amount_cents',p_amount_cents);
END $$;
CREATE FUNCTION public.pos_get_cash_additions(p_token text,p_location_id uuid) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v_operator record;
BEGIN
  SELECT * INTO v_operator FROM pos_operator_for_token(p_token,p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('ADMIN','OWNER','CAJA') THEN RAISE EXCEPTION 'Sesión vencida o sin permiso para la caja'; END IF;
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',m.id,'session_id',m.cash_session_id,'amount_cents',m.amount_cents,'note',m.reason,'created_at',m.created_at,'by',p.username) ORDER BY m.created_at),'[]'::jsonb)
    FROM cash_movements m JOIN cash_sessions cs ON cs.id=m.cash_session_id AND cs.location_id=p_location_id LEFT JOIN profiles p ON p.id=m.created_by
    WHERE m.type='INCOME' AND m.voided_at IS NULL AND cs.opened_at>now()-interval '120 days');
END $$;
REVOKE ALL ON FUNCTION public.pos_save_cash_addition(text,uuid,uuid,uuid,integer,text), public.pos_get_cash_additions(text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_save_cash_addition(text,uuid,uuid,uuid,integer,text), public.pos_get_cash_additions(text,uuid) TO anon, authenticated;
