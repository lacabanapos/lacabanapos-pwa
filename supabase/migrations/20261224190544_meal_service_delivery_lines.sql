SET LOCAL lock_timeout='4s';
-- Una entrega puede llevar varios precios por comida (desayunos de 3,50 y 4,00; solo sopa; etc.).
ALTER TABLE public.meal_service_deliveries ADD COLUMN IF NOT EXISTS lines jsonb;

CREATE FUNCTION public.pos_meal_service_save_delivery_lines(p_token text, p_location_id uuid, p_company_name text, p_service_date date, p_lines jsonb, p_notes text, p_operation_id uuid)
RETURNS public.meal_service_deliveries LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v_delivery public.meal_service_deliveries%rowtype; v_line jsonb; v_clean jsonb := '[]'::jsonb;
  v_meal text; v_qty integer; v_unit integer; v_total bigint := 0; v_operator record; v_location public.locations%rowtype; v_account public.meal_service_accounts%rowtype;
  v_q jsonb;
BEGIN
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token,p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('ADMIN','OWNER','CAJA') THEN RAISE EXCEPTION 'Sesión o permiso inválido'; END IF;
  IF length(trim(coalesce(p_company_name,'')))<2 OR length(trim(p_company_name))>160 OR p_service_date IS NULL OR p_operation_id IS NULL THEN RAISE EXCEPTION 'Completa empresa y fecha'; END IF;
  IF p_lines IS NULL OR jsonb_typeof(p_lines)<>'array' OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 60 THEN RAISE EXCEPTION 'Agrega al menos una comida'; END IF;
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    v_meal := v_line->>'meal'; v_qty := (v_line->>'quantity')::integer; v_unit := (v_line->>'unit_cents')::integer;
    IF v_meal IS NULL OR v_meal NOT IN ('breakfast','lunch','snack') OR v_qty IS NULL OR v_qty NOT BETWEEN 1 AND 10000 OR v_unit IS NULL OR v_unit NOT BETWEEN 1 AND 100000000 THEN RAISE EXCEPTION 'Cantidades o precios inválidos'; END IF;
    v_total := v_total + v_qty::bigint*v_unit;
    v_clean := v_clean || jsonb_build_object('meal',v_meal,'detail',left(trim(coalesce(v_line->>'detail','')),80),'quantity',v_qty,'unit_cents',v_unit);
  END LOOP;
  IF v_total<=0 OR v_total>2147483647 THEN RAISE EXCEPTION 'El total de la entrega debe ser mayor que cero y menor al límite'; END IF;
  SELECT * INTO v_delivery FROM public.meal_service_deliveries WHERE location_id=p_location_id AND client_operation_id=p_operation_id;
  IF FOUND THEN RETURN v_delivery; END IF;
  SELECT * INTO v_location FROM public.locations WHERE id=p_location_id;
  INSERT INTO public.meal_service_accounts(business_id,location_id,company_name,created_by)
    VALUES(v_location.business_id,p_location_id,trim(p_company_name),v_operator.user_id) ON CONFLICT (location_id,lower(company_name)) DO NOTHING;
  SELECT * INTO v_account FROM public.meal_service_accounts WHERE location_id=p_location_id AND lower(company_name)=lower(trim(p_company_name)) FOR UPDATE;
  IF NOT FOUND OR NOT v_account.active THEN RAISE EXCEPTION 'La cuenta de empresa está inactiva'; END IF;
  -- Cantidad por comida; el precio único solo se llena cuando toda esa comida costó lo mismo.
  SELECT jsonb_object_agg(meal, jsonb_build_object('q',q,'u',u)) INTO v_q FROM (
    SELECT value->>'meal' meal, sum((value->>'quantity')::integer) q, CASE WHEN count(DISTINCT value->>'unit_cents')=1 THEN min((value->>'unit_cents')::integer) ELSE 0 END u
    FROM jsonb_array_elements(v_clean) GROUP BY 1) g;
  INSERT INTO public.meal_service_deliveries(account_id,location_id,service_date,breakfast_quantity,breakfast_unit_cents,lunch_quantity,lunch_unit_cents,snack_quantity,snack_unit_cents,total_cents,notes,client_operation_id,created_by,lines)
    VALUES(v_account.id,p_location_id,p_service_date,
      coalesce((v_q#>>'{breakfast,q}')::integer,0),coalesce((v_q#>>'{breakfast,u}')::integer,0),coalesce((v_q#>>'{lunch,q}')::integer,0),coalesce((v_q#>>'{lunch,u}')::integer,0),
      coalesce((v_q#>>'{snack,q}')::integer,0),coalesce((v_q#>>'{snack,u}')::integer,0),v_total::integer,left(trim(coalesce(p_notes,'')),500),p_operation_id,v_operator.user_id,v_clean)
    ON CONFLICT(location_id,client_operation_id) DO NOTHING RETURNING * INTO v_delivery;
  IF NOT FOUND THEN SELECT * INTO v_delivery FROM public.meal_service_deliveries WHERE location_id=p_location_id AND client_operation_id=p_operation_id; RETURN v_delivery; END IF;
  INSERT INTO public.audit_events(actor_id,entity_type,entity_id,action,payload)
    VALUES(v_operator.user_id,'meal_service_delivery',v_delivery.id,'MEAL_SERVICE_DELIVERY_RECORDED',jsonb_build_object('company',v_account.company_name,'service_date',v_delivery.service_date,'total_cents',v_delivery.total_cents,'lines',v_clean));
  RETURN v_delivery;
END $$;
REVOKE ALL ON FUNCTION public.pos_meal_service_save_delivery_lines(text,uuid,text,date,jsonb,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_meal_service_save_delivery_lines(text,uuid,text,date,jsonb,text,uuid) TO anon, authenticated;

-- Prueba que se deshace sola.
DO $t$
DECLARE loc uuid; adm uuid; d meal_service_deliveries; d2 meal_service_deliveries; op uuid:=gen_random_uuid(); j jsonb; s text;
BEGIN
  BEGIN
    SELECT id INTO loc FROM locations WHERE name='ISIDRO AYORA' AND active;
    SELECT lm.profile_id INTO adm FROM location_memberships lm JOIN profiles p ON p.id=lm.profile_id WHERE lm.location_id=loc AND p.username='admin' AND lm.active LIMIT 1;
    INSERT INTO pos_operator_sessions(token_hash,profile_id,location_id,expires_at) VALUES(encode(extensions.digest('tmp-a','sha256'),'hex'),adm,loc,now()+interval '5 min');
    j:='[{"meal":"breakfast","quantity":3,"unit_cents":350},{"meal":"breakfast","quantity":2,"unit_cents":400},{"meal":"lunch","detail":"Solo sopa","quantity":4,"unit_cents":150}]';
    d:=pos_meal_service_save_delivery_lines('tmp-a',loc,'EMPRESA TMP',current_date,j,'',op);
    d2:=pos_meal_service_save_delivery_lines('tmp-a',loc,'EMPRESA TMP',current_date,j,'',op);
    ASSERT d.id=d2.id, 'repite';
    ASSERT d.total_cents=2450 AND d.breakfast_quantity=5 AND d.breakfast_unit_cents=0 AND d.lunch_unit_cents=150 AND jsonb_array_length(d.lines)=3, 'valores '||to_jsonb(d)::text;
    j:=pos_meal_service_list('tmp-a',loc,current_date,current_date);
    ASSERT j#>>'{accounts,0,balance_cents}'='2450' AND j#>>'{deliveries,0,lines,2,detail}'='Solo sopa', 'lista '||j::text;
    BEGIN PERFORM pos_meal_service_save_delivery_lines('tmp-a',loc,'EMPRESA TMP',current_date,'[{"meal":"lunch","quantity":1,"unit_cents":0}]','',gen_random_uuid()); s:='mal'; EXCEPTION WHEN others THEN s:=sqlerrm; END;
    ASSERT s LIKE 'Cantidades%', s;
    RAISE EXCEPTION USING ERRCODE='P0999', MESSAGE='deshacer';
  EXCEPTION WHEN SQLSTATE 'P0999' THEN NULL; END;
  IF EXISTS(SELECT 1 FROM meal_service_accounts WHERE company_name='EMPRESA TMP') THEN RAISE EXCEPTION 'quedó la prueba'; END IF;
END $t$;
NOTIFY pgrst,'reload schema';
