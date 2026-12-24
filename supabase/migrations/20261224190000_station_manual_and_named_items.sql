-- La comanda del asador incluye, además de sus categorías:
--   * productos que son asados por su nombre (p. ej. "Porción de carne asada");
--   * cualquier producto cuya nota diga "al asador", "asadero", "incluye asado" o "con asado".
DO $migration$
DECLARE v_def text; v_old text; v_new text;
BEGIN
  v_def := pg_get_functiondef('public.pos_station_queue(text,uuid,text,uuid[],timestamptz)'::regprocedure);
  v_old := 'OR (oi.product_id IS NULL AND lower(trim(oi.product_name)) IN (SELECT name FROM station_products)))';
  v_new := 'OR (oi.product_id IS NULL AND lower(trim(oi.product_name)) IN (SELECT name FROM station_products))
           OR (p_station = ''ASADOS'' AND (oi.product_name ~* ''\masad[oa]s?\M''
                OR coalesce(oi.notes,'''') ~* ''\m(asador|asadero|(incluye|con) asado)\M'')))';
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'pos_station_queue cambió: revisar antes de aplicar'; END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $migration$;
