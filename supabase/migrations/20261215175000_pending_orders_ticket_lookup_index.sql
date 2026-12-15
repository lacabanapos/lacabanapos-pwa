-- pos_get_orders fetches the newest ticket for each order with
-- WHERE tickets.order_id = orders.id ORDER BY created_at DESC LIMIT 1.
-- Without this index PostgreSQL rescans the tickets table for every active
-- order, causing the POS/PWA poll to exceed the statement timeout.
CREATE INDEX IF NOT EXISTS tickets_order_created_idx
  ON public.tickets (order_id, created_at DESC);
