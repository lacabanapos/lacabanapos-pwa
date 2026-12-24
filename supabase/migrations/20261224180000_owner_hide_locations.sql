-- El dueño puede ocultar un local de las listas sin desactivarlo ni borrar nada.
ALTER TABLE public.locations ADD COLUMN IF NOT EXISTS hidden boolean NOT NULL DEFAULT false;

-- La lista pública de ingreso solo ofrece locales activos y visibles.
ALTER POLICY "locations: public read for login" ON public.locations USING (active = true AND NOT hidden);

DROP FUNCTION public.pos_owner_list_business_locations_global(text);
CREATE FUNCTION public.pos_owner_list_business_locations_global(p_token text)
RETURNS TABLE(location_id uuid, location_name text, active boolean, created_at timestamptz, hidden boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v record;
BEGIN
  SELECT * INTO v FROM public.pos_owner_global_context(p_token);
  IF v.user_id IS NULL THEN RAISE EXCEPTION 'Sesión global vencida o sin permisos'; END IF;
  RETURN QUERY SELECT l.id,l.name,l.active,l.created_at,l.hidden FROM public.locations l
    WHERE l.business_id=v.business_id ORDER BY l.created_at,l.name;
END $$;
REVOKE ALL ON FUNCTION public.pos_owner_list_business_locations_global(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_owner_list_business_locations_global(text) TO anon, authenticated, service_role;

CREATE FUNCTION public.pos_owner_set_location_hidden_global(p_token text, p_target_location_id uuid, p_hidden boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v record; l public.locations%rowtype;
BEGIN
  SELECT * INTO v FROM public.pos_owner_global_context(p_token);
  IF v.user_id IS NULL THEN RAISE EXCEPTION 'Sesión global vencida o sin permisos'; END IF;
  IF p_hidden IS NULL THEN RAISE EXCEPTION 'Indica si el local se oculta o se muestra'; END IF;
  -- Un cambio a la vez por negocio: así nunca quedan todos ocultos.
  PERFORM 1 FROM public.businesses b WHERE b.id=v.business_id FOR UPDATE;
  SELECT * INTO l FROM public.locations x WHERE x.id=p_target_location_id AND x.business_id=v.business_id AND x.active FOR UPDATE;
  IF l.id IS NULL THEN RAISE EXCEPTION 'Ese local no pertenece a tu negocio o está desactivado'; END IF;
  IF l.hidden = p_hidden THEN RETURN p_hidden; END IF;
  IF p_hidden THEN
    IF EXISTS(SELECT 1 FROM public.cash_sessions c WHERE c.location_id=l.id AND c.status='OPEN') THEN
      RAISE EXCEPTION 'Ese local tiene la caja abierta. Ciérrala antes de ocultarlo.';
    END IF;
    IF NOT EXISTS(SELECT 1 FROM public.locations x WHERE x.business_id=v.business_id AND x.active AND NOT x.hidden AND x.id<>l.id) THEN
      RAISE EXCEPTION 'Debe quedar al menos un local visible.';
    END IF;
  END IF;
  UPDATE public.locations SET hidden=p_hidden WHERE id=l.id;
  INSERT INTO public.audit_events(actor_id,entity_type,entity_id,action,payload)
    VALUES(v.user_id,'LOCATION',l.id,CASE WHEN p_hidden THEN 'LOCATION_HIDDEN' ELSE 'LOCATION_SHOWN' END,jsonb_build_object('business_id',v.business_id,'location_id',l.id));
  RETURN p_hidden;
END $$;
REVOKE ALL ON FUNCTION public.pos_owner_set_location_hidden_global(text,uuid,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_owner_set_location_hidden_global(text,uuid,boolean) TO anon, authenticated;
