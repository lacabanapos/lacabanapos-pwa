SET LOCAL lock_timeout='4s';
-- Marcar desde el celular sin el QR: vale solo si el GPS dice que está en el local.
DO $p$ DECLARE d text:=pg_get_functiondef('public.pos_mark_attendance'::regproc); n text; a text; BEGIN
  a:=$a$  IF NOT EXISTS(SELECT 1 FROM public.pos_attendance_qr_codes q WHERE q.location_id=p_location_id AND q.expires_at>clock_timestamp()
    AND q.code_hash=encode(extensions.digest(coalesce(p_code,''),'sha256'),'hex')) THEN RAISE EXCEPTION 'El QR venció. Escanea el código actual del POS.'; END IF;
$a$;
  IF position(a in d)=0 THEN RAISE EXCEPTION 'No se encontró el control del QR'; END IF;
  n:=replace(d,a,'');
  a:=$a$  PERFORM pg_advisory_xact_lock(hashtextextended(v_operator.user_id::text||p_location_id::text,0));
  SELECT * INTO v_settings FROM public.pos_attendance_settings WHERE location_id=p_location_id;
$a$;
  IF position(a in n)=0 THEN RAISE EXCEPTION 'No se encontró la configuración'; END IF;
  n:=replace(n,a,a||$b$  IF NOT EXISTS(SELECT 1 FROM public.pos_attendance_qr_codes q WHERE q.location_id=p_location_id AND q.expires_at>clock_timestamp()
    AND q.code_hash=encode(extensions.digest(coalesce(p_code,''),'sha256'),'hex')) THEN
    IF v_settings.location_id IS NULL OR (v_settings.latitude=0 AND v_settings.longitude=0) THEN
      RAISE EXCEPTION '%', CASE WHEN coalesce(p_code,'')<>'' THEN 'El QR venció. Escanea el código actual del POS.' ELSE 'Este local solo permite marcar con el QR de la caja.' END;
    END IF;
    IF p_accuracy>v_settings.max_accuracy_m THEN RAISE EXCEPTION 'El GPS todavía no ubica bien tu celular. Acércate a la puerta y vuelve a intentar.'; END IF;
    v_distance:=111320*sqrt(power(p_latitude-v_settings.latitude,2)+power((p_longitude-v_settings.longitude)*cos(radians(v_settings.latitude)),2));
    IF v_distance>v_settings.radius_m+least(p_accuracy,60) THEN
      RAISE EXCEPTION 'Estás lejos del local (a unos %). Marca cuando llegues.', CASE WHEN v_distance<1000 THEN (ceil(v_distance/10)*10)::int||' metros' ELSE round(v_distance/1000,1)||' km' END;
    END IF;
  END IF;
$b$);
  n:=replace(n,'v_settings public.pos_attendance_settings%rowtype;','v_settings public.pos_attendance_settings%rowtype; v_distance numeric;');
  EXECUTE n;
  -- Guardar opciones fallaba: el límite permitido es 500.
  d:=pg_get_functiondef('public.pos_save_attendance_device_policy'::regproc);
  EXECUTE replace(replace(d,'0,0,1,1000,','0,0,10,150,'),'max_accuracy_m=1000,','');
END $p$;
-- Punto del local: el centro de las marcaciones hechas con el QR de la caja.
INSERT INTO public.pos_attendance_settings(location_id,latitude,longitude,radius_m,max_accuracy_m,bind_device,updated_by,updated_at)
SELECT l.id, percentile_cont(0.5) WITHIN GROUP(ORDER BY r.latitude)::numeric, percentile_cont(0.5) WITHIN GROUP(ORDER BY r.longitude)::numeric, 80, 150, false,
  (SELECT id FROM profiles WHERE username='superadmin' ORDER BY created_at LIMIT 1), now()
FROM locations l JOIN attendance_records r ON r.location_id=l.id AND r.latitude IS NOT NULL AND r.accuracy<60
WHERE l.name='ISIDRO AYORA' AND l.active GROUP BY l.id;
