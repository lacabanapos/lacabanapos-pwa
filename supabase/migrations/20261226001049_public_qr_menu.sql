SET LOCAL lock_timeout='4s';
-- Menú público con código QR. El nombre público es aparte: el del POS no cambia.
ALTER TABLE public.products ADD COLUMN menu_visible boolean NOT NULL DEFAULT true, ADD COLUMN menu_name text, ADD COLUMN menu_note text;
ALTER TABLE public.categories ADD COLUMN menu_name text, ADD COLUMN menu_order integer;
ALTER TABLE public.locations ADD COLUMN menu_slug text UNIQUE;

CREATE FUNCTION public.pos_public_menu(p_slug text) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $$
  SELECT jsonb_build_object('business',b.name,'location',l.name,'categories',coalesce((
    SELECT jsonb_agg(jsonb_build_object('name',coalesce(nullif(c.menu_name,''),c.name),'items',i.items) ORDER BY coalesce(c.menu_order,100+c.sort_order),c.name)
    FROM categories c JOIN LATERAL (SELECT jsonb_agg(jsonb_build_object('name',coalesce(nullif(p.menu_name,''),p.name),'note',nullif(p.menu_note,''),'price_cents',p.price_cents)
        ORDER BY p.sort_order,p.price_cents,coalesce(nullif(p.menu_name,''),p.name)) items
      FROM products p WHERE p.category_id=c.id AND p.active AND p.menu_visible AND p.price_cents>0) i ON i.items IS NOT NULL
    WHERE c.location_id=l.id AND c.active),'[]'::jsonb))
  FROM locations l JOIN businesses b ON b.id=l.business_id AND b.active WHERE l.menu_slug=lower(p_slug) AND l.active AND NOT l.hidden
$$;
CREATE FUNCTION public.pos_menu_admin_list(p_token text, p_location_id uuid) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v record;
BEGIN
  SELECT * INTO v FROM pos_operator_for_token(p_token,p_location_id);
  IF v.user_id IS NULL OR v.user_role NOT IN ('ADMIN','OWNER') THEN RAISE EXCEPTION 'Sesión vencida o sin permiso para el menú'; END IF;
  RETURN (SELECT jsonb_build_object('slug',l.menu_slug,'products',coalesce((SELECT jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'price_cents',p.price_cents,'visible',p.menu_visible,'menu_name',p.menu_name,'menu_note',p.menu_note,
      'category',coalesce(nullif(c.menu_name,''),c.name)) ORDER BY coalesce(c.menu_order,100+c.sort_order),c.name,p.sort_order,p.price_cents,p.name)
    FROM products p JOIN categories c ON c.id=p.category_id AND c.active WHERE p.location_id=l.id AND p.active),'[]'::jsonb)) FROM locations l WHERE l.id=p_location_id);
END $$;
CREATE FUNCTION public.pos_menu_admin_save(p_token text, p_location_id uuid, p_product_id uuid, p_visible boolean, p_name text, p_note text) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','extensions','pg_temp' AS $$
DECLARE v record;
BEGIN
  SELECT * INTO v FROM pos_operator_for_token(p_token,p_location_id);
  IF v.user_id IS NULL OR v.user_role NOT IN ('ADMIN','OWNER') THEN RAISE EXCEPTION 'Sesión vencida o sin permiso para el menú'; END IF;
  UPDATE products SET menu_visible=coalesce(p_visible,menu_visible), menu_name=nullif(left(trim(coalesce(p_name,'')),90),''), menu_note=nullif(left(trim(coalesce(p_note,'')),160),'') WHERE id=p_product_id AND location_id=p_location_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Producto no encontrado'; END IF;
  RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.pos_public_menu(text), public.pos_menu_admin_list(text,uuid), public.pos_menu_admin_save(text,uuid,uuid,boolean,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_public_menu(text), public.pos_menu_admin_list(text,uuid), public.pos_menu_admin_save(text,uuid,uuid,boolean,text,text) TO anon, authenticated;

UPDATE locations SET menu_slug='isidro-ayora' WHERE name='ISIDRO AYORA' AND active;
UPDATE categories c SET menu_order=v.o, menu_name=v.n FROM (VALUES('Desayunos',1,NULL),('Almuerzos',2,NULL),('Secos',3,'Secos y tongas'),('Asados',4,NULL),('Porciones',5,NULL),('Bebidas',6,NULL),('Helados',7,NULL),('General',8,'Otros')) v(k,o,n)
  WHERE c.name=v.k AND c.location_id=(SELECT id FROM locations WHERE menu_slug='isidro-ayora');
CREATE TEMP TABLE nombres(k text PRIMARY KEY, n text) ON COMMIT DROP;
INSERT INTO nombres VALUES
('bolón/huevo/bebida','Bolón con huevo y bebida'),('bolón/huevos revueltos/bebida','Bolón con huevos revueltos y bebida'),('bolón + bebida','Bolón con bebida'),('bolón + bistec + bebida','Bolón con bistec y bebida'),
('bolon-bebida-huevo-leche','Bolón con huevo, bebida y leche'),('bolon/huevo/bebida',NULL),('bolon/huevo','Bolón con huevo'),('bolón/huevos revueltos/','Bolón con huevos revueltos'),('bolon+bebida+bistec+huevo','Bolón con bistec, huevo y bebida'),('bolón (solo)','Bolón'),
('bistec de higado','Bistec de hígado'),('huevos pasados (unidad)','Huevo pasado'),('humita/llevar',NULL),
('patacón/bistec/bebida','Patacón con bistec y bebida'),('patacón/huevo/bebida','Patacón con huevo y bebida'),('patacon/huevo/bistec/bebida','Patacón con huevo, bistec y bebida'),
('patacones/bistec/','Patacones con bistec'),('patacones/bistec/bebida','Patacones con bistec y bebida'),('patacones/bistec/huevo/bebida','Patacones con bistec, huevo y bebida'),('patacones/tortilla d huevo','Patacones con tortilla de huevo'),('patacones/tortilla d huevo/bebida','Patacones con tortilla de huevo y bebida'),
('tortilla d huevo/patacón/bebida','Tortilla de huevo con patacón y bebida'),('tortilla de huevo chicharron','Tortilla de huevo con chicharrón'),('tortilla de maiz','Tortilla de maíz'),('tortilla de verde queso','Tortilla de verde con queso'),('tortilla de verde( q)',NULL),
('tortilla h vegetales','Tortilla de huevo con vegetales'),('tortilla huevo q','Tortilla de huevo con queso'),('tortilla m o ch/huevo/bebid','Tortilla mixta o de chicharrón con huevo y bebida'),('tortilla m o q/bistec/bebida',NULL),
('tortilla q/bistec/bebida','Tortilla de queso con bistec y bebida'),('tortilla q/huevo/bebid','Tortilla de queso con huevo y bebida'),('tortilla v chicharron','Tortilla de verde con chicharrón'),('tortilla v mixta','Tortilla de verde mixta'),
('tortilla verde (ch*m)/huevo/bistec/bebida','Tortilla de verde mixta o de chicharrón con huevo, bistec y bebida'),('tortilla verde (m o ch)/huevos revueltos/','Tortilla de verde mixta o de chicharrón con huevos revueltos'),('tortilla verde (m o ch)/huevos revueltos/bebida','Tortilla de verde mixta o de chicharrón con huevos revueltos y bebida'),
('tortilla verde (q)/huevo/bistec/bebida','Tortilla de verde con queso, huevo, bistec y bebida'),('tortilla verde (q)/huevos revueltos/','Tortilla de verde con queso y huevos revueltos'),('tortilla verde (q)/huevos revueltos/bebida','Tortilla de verde con queso, huevos revueltos y bebida'),
('almuerzo llevar','Almuerzo para llevar'),('segundo solo','Solo segundo'),('sopa','Solo sopa'),
('asado de carne ext',NULL),('asado de chuleta ext',NULL),('asado de costilla ext',NULL),('asados de pollo ext',NULL),('asado pescado','Asado de pescado'),('asado picaña','Asado de picaña'),('parrillada pollo, carne, chuleta','Parrillada de pollo, carne y chuleta'),
('porción asado carne','Porción de asado de carne'),('porción asado chuleta','Porción de asado de chuleta'),('porción asado costilla','Porción de asado de costilla'),('porción asado pescado','Porción de asado de pescado'),('porción asado pollo','Porción de asado de pollo'),
('bebida',NULL),('helado',NULL),('cafe latte','Café latte'),('cafe pasado','Café pasado'),('cafe pasado lojano','Café pasado lojano'),('cafe soluble','Café soluble'),('cappuccino','Capuchino'),('capuchino frio','Capuchino frío'),('doble espresso','Doble espresso'),('latte frio','Latte frío'),('mocaccino frioo','Mocaccino frío'),('spanish latte frio','Spanish latte frío'),('vaso de jugo gde','Vaso de jugo grande'),
('cafe figueroa','Café Figueroa'),('dulces manaba','Dulces manabas'),('splenda',NULL),('stevia',NULL),('tarrina',NULL),('tarrina (llevar)',NULL),
('porción arroz','Porción de arroz'),('porción bistec','Porción de bistec'),('porción chicharron','Porción de chicharrón'),('porción chifle','Porción de chifle'),('porción guatita','Porción de guatita'),('porción maduro','Porción de maduro'),('porción patacones','Porción de patacones'),('porción queso','Porción de queso'),('porción salprieta','Porción de salprieta'),
('porción seco chivo','Porción de seco de chivo'),('porción seco costilla','Porción de seco de costilla'),('porción seco gallina','Porción de seco de gallina'),('porción seco pato','Porción de seco de pato'),('porción seco pollo','Porción de seco de pollo'),
('porción de carne asada',NULL),('porción de chuleta asada',NULL),('porción de costilla asada',NULL),('porción de pollo asado',NULL),
('mixto plato a la carta','Plato mixto a la carta'),('tongas gallina','Tonga de gallina');
UPDATE products p SET menu_name=n.n, menu_visible=(n.n IS NOT NULL) FROM nombres n
  WHERE p.location_id=(SELECT id FROM locations WHERE menu_slug='isidro-ayora') AND n.k=trim(lower(regexp_replace(replace(p.name,'\','/'),'\s*/\s*','/','g')));
-- Dos productos iguales al mismo precio: en el menú sale uno.
UPDATE products p SET menu_visible=false WHERE p.menu_name IS NOT NULL AND EXISTS(SELECT 1 FROM products q WHERE q.location_id=p.location_id AND q.active AND q.menu_visible AND q.menu_name=p.menu_name AND q.price_cents=p.price_cents AND q.id<p.id);
DO $t$ DECLARE j jsonb:=pos_public_menu('isidro-ayora'); BEGIN
  ASSERT jsonb_array_length(j->'categories')>=6, j::text; ASSERT pos_public_menu('no-existe') IS NULL; ASSERT j::text !~ 'Splenda|image|location_id'; END $t$;
NOTIFY pgrst,'reload schema';
