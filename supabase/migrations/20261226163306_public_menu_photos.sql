SET LOCAL lock_timeout='4s';
-- El menú solo dice qué platos tienen foto; cada foto se pide aparte, cuando el plato aparece en pantalla.
CREATE OR REPLACE FUNCTION public.pos_public_menu(p_slug text) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
  SELECT jsonb_build_object('business',b.name,'location',l.name,'categories',coalesce((
    SELECT jsonb_agg(jsonb_build_object('name',coalesce(nullif(c.menu_name,''),c.name),'items',i.items) ORDER BY coalesce(c.menu_order,100+c.sort_order),c.name)
    FROM categories c JOIN LATERAL (SELECT jsonb_agg(jsonb_build_object('name',coalesce(nullif(p.menu_name,''),p.name),'note',nullif(p.menu_note,''),'price_cents',p.price_cents,
          'photo',CASE WHEN p.image_data LIKE 'data:image/%' THEN p.id END)
        ORDER BY p.sort_order,p.price_cents,coalesce(nullif(p.menu_name,''),p.name)) items
      FROM products p WHERE p.category_id=c.id AND p.active AND p.menu_visible AND p.price_cents>0) i ON i.items IS NOT NULL
    WHERE c.location_id=l.id AND c.active),'[]'::jsonb))
  FROM locations l JOIN businesses b ON b.id=l.business_id AND b.active WHERE l.menu_slug=lower(p_slug) AND l.active AND NOT l.hidden
$$;
CREATE FUNCTION public.pos_public_menu_photo(p_slug text, p_photo uuid) RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
  SELECT p.image_data FROM products p JOIN categories c ON c.id=p.category_id AND c.active JOIN locations l ON l.id=p.location_id AND l.active AND NOT l.hidden JOIN businesses b ON b.id=l.business_id AND b.active
  WHERE p.id=p_photo AND l.menu_slug=lower(p_slug) AND p.active AND p.menu_visible AND p.image_data LIKE 'data:image/%'
$$;
REVOKE ALL ON FUNCTION public.pos_public_menu_photo(text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_public_menu_photo(text,uuid) TO anon, authenticated;
DO $t$ DECLARE v uuid; BEGIN
  SELECT p.id INTO v FROM products p JOIN locations l ON l.id=p.location_id JOIN categories c ON c.id=p.category_id AND c.active WHERE l.menu_slug='isidro-ayora' AND p.active AND p.menu_visible LIMIT 1;
  ASSERT pos_public_menu_photo('isidro-ayora',v) IS NULL;
  BEGIN
    UPDATE products SET image_data='data:image/png;base64,AA' WHERE id=v;
    ASSERT pos_public_menu_photo('isidro-ayora',v)='data:image/png;base64,AA';
    ASSERT pos_public_menu('isidro-ayora')::text LIKE '%'||v||'%';
    ASSERT pos_public_menu_photo('otro',v) IS NULL;
    UPDATE products SET menu_visible=false WHERE id=v;
    ASSERT pos_public_menu_photo('isidro-ayora',v) IS NULL;
    RAISE EXCEPTION USING ERRCODE='P0999';
  EXCEPTION WHEN SQLSTATE 'P0999' THEN NULL; END;
  ASSERT pos_public_menu_photo('isidro-ayora',v) IS NULL;
END $t$;
NOTIFY pgrst,'reload schema';
