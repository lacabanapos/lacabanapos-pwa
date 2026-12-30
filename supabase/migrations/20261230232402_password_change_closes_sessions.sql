SET LOCAL lock_timeout='4s';
-- Al cambiar la clave o desactivar a alguien, se cierran sus sesiones abiertas y dejan de llegarle avisos.
CREATE FUNCTION private.close_sessions_on_credential_change() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
BEGIN
  DELETE FROM public.pos_operator_sessions WHERE profile_id=NEW.id;
  DELETE FROM public.push_subscriptions WHERE profile_id=NEW.id;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION private.close_sessions_on_credential_change() FROM PUBLIC;
CREATE TRIGGER profiles_close_sessions AFTER UPDATE OF password_hash, active ON public.profiles FOR EACH ROW
  WHEN (OLD.password_hash IS DISTINCT FROM NEW.password_hash OR (OLD.active AND NOT NEW.active))
  EXECUTE FUNCTION private.close_sessions_on_credential_change();
