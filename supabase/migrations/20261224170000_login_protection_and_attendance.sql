-- Protección contra adivinar claves y correcciones de asistencia.
-- Reemplaza funciones existentes conservando sus nombres, parámetros y resultados.

-- 1) Límite de intentos ---------------------------------------------------------
CREATE TABLE IF NOT EXISTS private.login_attempts (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  subject text NOT NULL, ip text NOT NULL, ok boolean NOT NULL, at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS login_attempts_subject_idx ON private.login_attempts (subject, at DESC);
CREATE INDEX IF NOT EXISTS login_attempts_ip_idx ON private.login_attempts (ip, at DESC);
ALTER TABLE private.login_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.login_attempts FROM PUBLIC, anon, authenticated;

-- La dirección la escribe Cloudflare; quien llama no puede falsificarla.
CREATE OR REPLACE FUNCTION private.client_ip() RETURNS text LANGUAGE sql STABLE SET search_path TO '' AS $$
  SELECT coalesce(nullif(h->>'cf-connecting-ip',''), nullif(h->>'x-real-ip',''), 'desconocida')
  FROM (SELECT coalesce(nullif(pg_catalog.current_setting('request.headers', true),''),'{}')::json AS h) x
$$;

-- Se bloquea por persona y dirección, para que nadie de fuera pueda dejar sin
-- entrar al personal que ya ingresaba desde el local.
CREATE OR REPLACE FUNCTION private.guard_login(p_subject text) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
DECLARE v_ip text := private.client_ip(); v_last_ok timestamptz; v_5m int; v_1h int; v_24h int; v_ip_1h int; v_all int;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('login:' || p_subject, 0));
  SELECT max(at) INTO v_last_ok FROM private.login_attempts WHERE subject = p_subject AND ip = v_ip AND ok;
  SELECT count(*) FILTER (WHERE at > now() - interval '5 minutes'), count(*) FILTER (WHERE at > now() - interval '1 hour'), count(*)
    INTO v_5m, v_1h, v_24h FROM private.login_attempts
   WHERE subject = p_subject AND ip = v_ip AND NOT ok AND at > greatest(now() - interval '24 hours', coalesce(v_last_ok, '-infinity'));
  IF v_24h >= 40 THEN RAISE EXCEPTION 'Demasiados intentos fallidos. Pide al administrador que cambie tu clave o prueba mañana.'; END IF;
  IF v_1h >= 20 THEN RAISE EXCEPTION 'Demasiados intentos fallidos. Espera una hora para volver a probar.'; END IF;
  IF v_5m >= 8 THEN RAISE EXCEPTION 'Demasiados intentos fallidos. Espera 5 minutos para volver a probar.'; END IF;
  SELECT count(*) INTO v_ip_1h FROM private.login_attempts WHERE ip = v_ip AND NOT ok AND at > now() - interval '1 hour';
  IF v_ip_1h >= 80 THEN RAISE EXCEPTION 'Demasiados intentos fallidos desde esta conexión. Espera una hora.'; END IF;
  IF v_last_ok IS NULL OR v_last_ok < now() - interval '30 days' THEN
    SELECT count(*) INTO v_all FROM private.login_attempts WHERE subject = p_subject AND NOT ok AND at > now() - interval '24 hours';
    IF v_all >= 100 THEN RAISE EXCEPTION 'Esta cuenta está protegida por muchos intentos fallidos. Ingresa desde el local o prueba mañana.'; END IF;
  END IF;
END $$;

-- Un RAISE desharía este registro: al fallar, las funciones de ingreso no lanzan
-- error, devuelven cero filas y los programas ya lo muestran como clave incorrecta.
CREATE OR REPLACE FUNCTION private.note_login(p_subject text, p_ok boolean) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
BEGIN
  INSERT INTO private.login_attempts(subject, ip, ok) VALUES (p_subject, private.client_ip(), p_ok);
  DELETE FROM private.login_attempts WHERE at < now() - interval '31 days';
END $$;
REVOKE ALL ON FUNCTION private.client_ip(), private.guard_login(text), private.note_login(text, boolean) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.pos_login_session(p_username text, p_password text, p_location_id uuid)
RETURNS TABLE(session_token text, user_id uuid, username text, display_name text, user_role text, location_name text, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v_profile public.profiles%rowtype; v_role text; v_location_name text; v_token text;
  v_subject text := p_location_id::text || ':' || left(lower(trim(coalesce(p_username,''))), 60);
BEGIN
  SELECT l.name INTO v_location_name FROM public.locations l WHERE l.id = p_location_id AND l.active;
  IF v_location_name IS NULL THEN RAISE EXCEPTION 'Terminal no encontrada'; END IF;
  PERFORM private.guard_login(v_subject);
  SELECT p.* INTO v_profile FROM public.location_memberships lm JOIN public.profiles p ON p.id = lm.profile_id
   WHERE lm.location_id = p_location_id AND lm.active AND p.active AND lower(trim(p.username)) = lower(trim(p_username))
     AND p.password_hash = encode(extensions.digest(coalesce(p_password,'') || '_cabana_pos_salt','sha256'),'hex') LIMIT 1;
  IF v_profile.id IS NULL THEN PERFORM private.note_login(v_subject, false); RETURN; END IF;
  PERFORM private.note_login(v_subject, true);
  SELECT lm.role INTO v_role FROM public.location_memberships lm WHERE lm.location_id=p_location_id AND lm.profile_id=v_profile.id AND lm.active;
  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  INSERT INTO public.pos_operator_sessions(token_hash, profile_id, location_id, expires_at)
  VALUES (encode(extensions.digest(v_token,'sha256'),'hex'), v_profile.id, p_location_id, now() + interval '12 hours');
  RETURN QUERY SELECT v_token, v_profile.id, v_profile.username, coalesce(nullif(v_profile.display_name,''),v_profile.username), v_role, v_location_name, now() + interval '12 hours';
END $$;

CREATE OR REPLACE FUNCTION public.pos_login_session_by_user_id(p_user_id uuid, p_password text, p_location_id uuid)
RETURNS TABLE(session_token text, user_id uuid, username text, display_name text, user_role text, location_name text, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v_username text;
BEGIN
  SELECT p.username INTO v_username FROM public.location_memberships lm JOIN public.profiles p ON p.id = lm.profile_id
   WHERE lm.location_id = p_location_id AND lm.profile_id = p_user_id AND lm.active AND p.active;
  -- Mismo contador que el ingreso por nombre: no hay dos puertas con límites aparte.
  RETURN QUERY SELECT s.* FROM public.pos_login_session(coalesce(v_username, p_user_id::text), p_password, p_location_id) s WHERE s.user_id = p_user_id;
END $$;

CREATE OR REPLACE FUNCTION public.pos_login_terminal_session(p_username text, p_password text, p_location_id uuid, p_device_id text)
RETURNS TABLE(session_token text, user_id uuid, username text, display_name text, user_role text, location_name text, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
BEGIN
  IF NOT EXISTS(SELECT 1 FROM public.locations l WHERE l.id = p_location_id AND l.active) THEN RAISE EXCEPTION 'Sucursal no encontrada o inactiva'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.pos_terminal_devices d WHERE d.device_id=trim(coalesce(p_device_id,'')) AND d.location_id=p_location_id AND d.active) THEN
    RAISE EXCEPTION 'Este POS aún no está aprobado. Solicita acceso al administrador desde la pantalla inicial.';
  END IF;
  RETURN QUERY SELECT s.* FROM public.pos_login_session(p_username, p_password, p_location_id) s;
END $$;

CREATE OR REPLACE FUNCTION public.pos_superadmin_login(p_login text, p_password text)
RETURNS TABLE(session_token text, user_id uuid, username text, display_name text, user_role text, location_id uuid, location_name text, business_name text, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'private', 'extensions', 'pg_temp' AS $$
DECLARE v_profile public.profiles%rowtype; v_business record; v_token text; v_exp timestamptz; v_subject text := 'dueno:' || left(lower(trim(coalesce(p_login,''))), 120);
BEGIN
  IF length(trim(coalesce(p_login,'')))<3 OR length(coalesce(p_password,''))<1 THEN RAISE EXCEPTION 'Correo/usuario o contraseña incorrectos'; END IF;
  PERFORM private.guard_login(v_subject);
  SELECT p.* INTO v_profile FROM public.profiles p
   WHERE p.active AND (lower(trim(p.username))=lower(trim(p_login)) OR lower(trim(coalesce(p.recovery_email,'')))=lower(trim(p_login)))
     AND p.password_hash=encode(extensions.digest(p_password||'_cabana_pos_salt','sha256'),'hex')
     AND (p.platform_role='SUPERADMIN' OR EXISTS(SELECT 1 FROM public.business_memberships bm WHERE bm.user_id=p.id AND bm.active AND bm.role='OWNER')) LIMIT 1;
  IF v_profile.id IS NULL THEN PERFORM private.note_login(v_subject, false); RETURN; END IF;
  PERFORM private.note_login(v_subject, true);
  SELECT b.id business_id,b.name business_name INTO v_business
    FROM public.business_memberships bm JOIN public.businesses b ON b.id=bm.business_id AND b.active
   WHERE bm.user_id=v_profile.id AND bm.active AND bm.role IN ('ADMIN','OWNER')
   ORDER BY CASE WHEN bm.role='OWNER' THEN 0 ELSE 1 END,b.created_at,b.id LIMIT 1;
  IF v_business.business_id IS NULL THEN RAISE EXCEPTION 'La cuenta no está vinculada a un negocio activo.'; END IF;
  v_token:=encode(extensions.gen_random_bytes(32),'hex'); v_exp:=now()+interval '12 hours';
  INSERT INTO public.pos_operator_sessions(token_hash,profile_id,location_id,business_id,expires_at)
    VALUES(encode(extensions.digest(v_token,'sha256'),'hex'),v_profile.id,NULL,v_business.business_id,v_exp);
  RETURN QUERY SELECT v_token,v_profile.id,v_profile.username,coalesce(nullif(v_profile.display_name,''),v_profile.username),'OWNER'::text,NULL::uuid,NULL::text,v_business.business_name,v_exp;
END $$;

-- 2) Asistencia -----------------------------------------------------------------
-- Quien olvidó marcar la salida quedaba atascado: al día siguiente el sistema le
-- pedía "salida" y nunca podía volver a marcar bien su entrada.
CREATE OR REPLACE FUNCTION public.pos_get_last_attendance(p_token text, p_location_id uuid, p_user_id uuid)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v_operator record; v_type text; v_at timestamptz;
BEGIN
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token,p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_id<>p_user_id THEN RAISE EXCEPTION 'Sesión inválida para consultar asistencia'; END IF;
  SELECT ar.type, ar.recorded_at INTO v_type, v_at FROM public.attendance_records ar WHERE ar.user_id=p_user_id AND ar.location_id=p_location_id
    ORDER BY ar.recorded_at DESC,ar.id DESC LIMIT 1;
  RETURN CASE WHEN v_type='ENTRY' AND v_at < now() - interval '18 hours' THEN 'EXIT' ELSE v_type END;
END $$;

DO $migration$
DECLARE v_def text; v_old text; v_new text;
BEGIN
  v_def := pg_get_functiondef('public.pos_mark_attendance(text,uuid,text,text,text,text,numeric,numeric,numeric)'::regprocedure);
  v_old := 'SELECT ar.type INTO v_last FROM public.attendance_records ar WHERE ar.user_id=v_operator.user_id AND ar.location_id=p_location_id ORDER BY ar.recorded_at DESC,ar.id DESC LIMIT 1;';
  v_new := 'SELECT CASE WHEN ar.type=''ENTRY'' AND ar.recorded_at < now() - interval ''18 hours'' THEN ''EXIT'' ELSE ar.type END INTO v_last FROM public.attendance_records ar WHERE ar.user_id=v_operator.user_id AND ar.location_id=p_location_id ORDER BY ar.recorded_at DESC,ar.id DESC LIMIT 1;
  IF EXISTS(SELECT 1 FROM public.attendance_records ar WHERE ar.user_id=v_operator.user_id AND ar.location_id=p_location_id AND ar.recorded_at > now() - interval ''2 minutes'') THEN RAISE EXCEPTION ''Ya marcaste hace un momento. Espera dos minutos si necesitas marcar otra vez.''; END IF;';
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'pos_mark_attendance cambió: revisar antes de aplicar'; END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $migration$;

CREATE OR REPLACE FUNCTION public.pos_admin_add_attendance(p_token text, p_location_id uuid, p_user_id uuid, p_type text, p_recorded_at timestamptz, p_reason text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions', 'pg_temp' AS $$
DECLARE v_operator record; v_id uuid; v_previous text; v_next text;
BEGIN
  SELECT * INTO v_operator FROM public.pos_operator_for_token(p_token,p_location_id);
  IF v_operator.user_id IS NULL OR v_operator.user_role NOT IN ('ADMIN','OWNER') THEN RAISE EXCEPTION 'Solo administración puede agregar marcaciones'; END IF;
  IF p_type NOT IN ('ENTRY','EXIT') OR p_recorded_at IS NULL OR p_recorded_at > now() OR p_recorded_at < now() - interval '60 days' OR length(trim(coalesce(p_reason,'')))<5 THEN
    RAISE EXCEPTION 'Hora o motivo inválido';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.location_memberships lm WHERE lm.location_id=p_location_id AND lm.profile_id=p_user_id) THEN RAISE EXCEPTION 'Ese trabajador no pertenece a la sucursal'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_user_id::text||p_location_id::text,0));
  SELECT ar.type INTO v_previous FROM public.attendance_records ar WHERE ar.user_id=p_user_id AND ar.location_id=p_location_id AND ar.recorded_at<=p_recorded_at ORDER BY ar.recorded_at DESC LIMIT 1;
  SELECT ar.type INTO v_next FROM public.attendance_records ar WHERE ar.user_id=p_user_id AND ar.location_id=p_location_id AND ar.recorded_at>p_recorded_at ORDER BY ar.recorded_at LIMIT 1;
  IF p_type='EXIT' AND coalesce(v_previous,'')<>'ENTRY' THEN RAISE EXCEPTION 'A esa hora no había una entrada abierta'; END IF;
  IF p_type='ENTRY' AND coalesce(v_next,'')<>'EXIT' THEN RAISE EXCEPTION 'Después de esa hora no hay una salida que completar'; END IF;
  INSERT INTO public.attendance_records(user_id,location_id,type,recorded_at,client_event_id,device_id,status,correction_reason,corrected_by,corrected_at)
  VALUES(p_user_id,p_location_id,p_type,p_recorded_at,'admin-'||gen_random_uuid(),'administracion','CORRECTED',left(trim(p_reason),300),v_operator.user_id,now()) RETURNING id INTO v_id;
  INSERT INTO public.audit_events(actor_id,entity_type,entity_id,action,payload)
  VALUES(v_operator.user_id,'attendance_record',v_id,'ATTENDANCE_ADDED',jsonb_build_object('location_id',p_location_id,'user_id',p_user_id,'type',p_type,'recorded_at',p_recorded_at,'reason',left(trim(p_reason),300)));
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION public.pos_admin_add_attendance(text, uuid, uuid, text, timestamptz, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_admin_add_attendance(text, uuid, uuid, text, timestamptz, text) TO anon, authenticated;

-- 3) Ninguna versión usa usuarios de Supabase Auth: esos permisos directos sobraban.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
