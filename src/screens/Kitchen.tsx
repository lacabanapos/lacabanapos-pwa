import { useState, useEffect, useRef } from 'react';
import { getOperatorToken, useAuth } from '../lib/auth';
import { supabase } from '../lib/supabase';
import { Order } from '../types';
import { useNavigate } from 'react-router-dom';
import { PackageOpen } from 'lucide-react';

const STATUS_LABELS: Record<string, string> = {
  RECEIVED: 'Recibido',
  PREPARING: 'Preparando',
  READY: 'Despachado',
  SERVED: 'Servido',
  CANCELLED: 'Anulado',
};

const STATUS_COLORS: Record<string, string> = {
  RECEIVED: 'var(--accent-received)',
  PREPARING: 'var(--accent-preparing)',
  READY: 'var(--accent-ready)',
  SERVED: 'var(--text3)',
  CANCELLED: 'var(--accent-cancelled)',
};

export default function Kitchen() {
  const { user, locationId, locationName, logout, ownerInspection, returnToBranches } = useAuth();
  const navigate = useNavigate();
  const [orders, setOrders] = useState<Order[]>([]);
  const [filter, setFilter] = useState('all');
  const [expandedIds, setExpandedIds] = useState<Set<string>>(new Set());
  const [recentlyUpdatedOrderIds, setRecentlyUpdatedOrderIds] = useState<Set<string>>(new Set());
  const [newItemIds, setNewItemIds] = useState<Set<string>>(new Set());
  const [loading, setLoading] = useState(true);
  const [updatingOrderId, setUpdatingOrderId] = useState<string | null>(null);
  const updatingOrderIdRef = useRef<string | null>(null);
  const knownOrdersRef = useRef<Set<string>>(new Set());
  const knownItemIdsRef = useRef<Map<string, Set<string>>>(new Map());
  const orderBaselineInitializedRef = useRef(false);
  const audioCtxRef = useRef<AudioContext | null>(null);

  useEffect(() => {
    if (!user || !locationId) {
      navigate('/login');
      return;
    }
    loadOrders();
    const channel = supabase.channel(`kitchen-${locationId}`)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'orders', filter: `location_id=eq.${locationId}` }, loadOrders)
      .subscribe();
    const poll = window.setInterval(() => void loadOrders(), 4000);
    return () => { void supabase.removeChannel(channel); window.clearInterval(poll); };
  }, [user, locationId]);

  useEffect(() => {
    const unlock = () => {
      try {
        if (!audioCtxRef.current) audioCtxRef.current = new AudioContext();
        if (audioCtxRef.current.state === 'suspended') void audioCtxRef.current.resume();
      } catch {}
    };
    window.addEventListener('pointerdown', unlock, { once: true });
    window.addEventListener('keydown', unlock, { once: true });
    return () => {
      window.removeEventListener('pointerdown', unlock);
      window.removeEventListener('keydown', unlock);
    };
  }, []);

  async function loadOrders() {
    if (!locationId) return;
    try {
      const { data, error } = await supabase.rpc('pos_get_orders', {
        p_token: getOperatorToken(), p_location_id: locationId, p_scope: 'KITCHEN',
      });
      if (error) throw error;

      const newOrders = (data || []).map((o: any) => ({
        ...o,
        items: (o.items || []).map((item: any) => ({
          ...item,
          unit_price_cents: item.unit_price_cents ?? Math.round(Number(item.unit_price || 0) * 100),
        })),
        // New orders persist the sender name.  The relation is only a
        // compatibility fallback for orders created before that fix.
        waiter_name: o.waiter_name || 'Mesero no identificado',
      })) as Order[];

      const previouslyKnown = knownOrdersRef.current;
      const { addedItemIds, updatedOrderIds } = checkNewOrders(newOrders);
      setOrders(newOrders);
      if (addedItemIds.size) {
        setNewItemIds((current) => new Set([...current, ...addedItemIds]));
        setRecentlyUpdatedOrderIds((current) => new Set([...current, ...updatedOrderIds]));
      }
      setExpandedIds((current) => {
        const next = new Set(current);
        newOrders.filter((order) => !previouslyKnown.has(order.id) && (order.status === 'RECEIVED' || order.status === 'PREPARING'))
          .forEach((order) => next.add(order.id));
        updatedOrderIds.forEach((id) => next.add(id));
        return next;
      });
    } catch (err) {
      console.error('Error loading orders:', err);
    } finally {
      setLoading(false);
    }
  }

  function checkNewOrders(newOrders: Order[]) {
    const addedItemIds = new Set<string>();
    const updatedOrderIds = new Set<string>();
    const currentItemIds = new Map<string, Set<string>>();
    let hasNewOrder = false;
    for (const order of newOrders) {
      if (order.status === 'RECEIVED' && !knownOrdersRef.current.has(order.id)) {
        if (orderBaselineInitializedRef.current) {
          hasNewOrder = true;
        }
      }
      const itemIds = new Set((order.items || []).map((item) => item.id));
      const previousItemIds = knownItemIdsRef.current.get(order.id);
      if (orderBaselineInitializedRef.current && previousItemIds) {
        for (const itemId of itemIds) {
          if (!previousItemIds.has(itemId)) {
            addedItemIds.add(itemId);
            updatedOrderIds.add(order.id);
          }
        }
      }
      currentItemIds.set(order.id, itemIds);
    }
    knownOrdersRef.current = new Set(newOrders.map((o) => o.id));
    knownItemIdsRef.current = currentItemIds;
    if (orderBaselineInitializedRef.current && (hasNewOrder || addedItemIds.size > 0)) {
      playNotification();
      if (navigator.vibrate) navigator.vibrate([120, 70, 120]);
    }
    orderBaselineInitializedRef.current = true;
    return { addedItemIds, updatedOrderIds };
  }

  function playNotification() {
    try {
      if (!audioCtxRef.current) {
        audioCtxRef.current = new AudioContext();
      }
      const ctx = audioCtxRef.current;
      const now = ctx.currentTime;
      [523, 783, 1046].forEach((freq, i) => {
        const osc = ctx.createOscillator();
        const gain = ctx.createGain();
        osc.frequency.value = freq;
        gain.gain.setValueAtTime(0.001, now + i * 0.12);
        gain.gain.exponentialRampToValueAtTime(0.15, now + i * 0.12 + 0.02);
        gain.gain.exponentialRampToValueAtTime(0.001, now + i * 0.12 + 0.14);
        osc.connect(gain);
        gain.connect(ctx.destination);
        osc.start(now + i * 0.12);
        osc.stop(now + i * 0.12 + 0.15);
      });
    } catch {}
  }

  async function changeStatus(id: string, status: string) {
    // State updates render asynchronously. A ref closes the small window in
    // which two quick taps could submit the same transition twice.
    if (updatingOrderIdRef.current) return;
    updatingOrderIdRef.current = id;
    setUpdatingOrderId(id);
    try {
      const { error } = await supabase.rpc('pos_update_order_status', {
        p_token: getOperatorToken(), p_order_id: id,
        p_status: status,
      });
      if (error) throw error;
      if (navigator.vibrate) navigator.vibrate([50, 30, 50]);
      if (status === 'PREPARING') {
        const order = orders.find((item) => item.id === id);
        const orderItemIds = new Set((order?.items || []).map((item) => item.id));
        setNewItemIds((current) => new Set([...current].filter((itemId) => !orderItemIds.has(itemId))));
        setRecentlyUpdatedOrderIds((current) => { const next = new Set(current); next.delete(id); return next; });
      }
      loadOrders();
    } catch (err: any) {
      await loadOrders();
      alert('No se pudo actualizar el pedido: ' + (err.message || 'Intenta de nuevo.'));
    } finally {
      updatingOrderIdRef.current = null;
      setUpdatingOrderId(null);
    }
  }

  async function cancelOrder(id: string) {
    if (!confirm('Anular orden #' + id.slice(0, 8) + '?')) return;
    try {
      const { error } = await supabase.rpc('pos_cancel_order', { p_token: getOperatorToken(), p_order_id: id });
      if (error) throw error;
      if (navigator.vibrate) navigator.vibrate([100, 50, 100]);
      loadOrders();
    } catch (err: any) {
      alert('Error: ' + err.message);
    }
  }

  function getTimeAgo(ts: string) {
    if (!ts) return '';
    const diff = Math.floor((Date.now() - new Date(ts).getTime()) / 60000);
    if (diff < 1) return 'ahora';
    if (diff < 60) return diff + 'm';
    return Math.floor(diff / 60) + 'h ' + (diff % 60) + 'm';
  }

  const filtered = (filter === 'all'
    ? orders
    : orders.filter((o) => o.status === filter))
    .slice()
    .sort((a, b) => Number(recentlyUpdatedOrderIds.has(b.id)) - Number(recentlyUpdatedOrderIds.has(a.id)));

  return (
    <div className="kitchen-app">
      <div className="topbar">
        <div className="topbar-brand">
          <div className="topbar-logo">
            <svg viewBox="0 0 24 24" fill="none" strokeWidth="2.5" strokeLinecap="round" strokeLinejoin="round">
              <path d="M17 21v-2a4 4 0 0 0-4-4H5a4 4 0 0 0-4 4v2" />
              <circle cx="9" cy="7" r="4" />
              <path d="M23 21v-2a4 4 0 0 0-3-3.87" />
              <path d="M16 3.13a4 4 0 0 1 0 7.75" />
            </svg>
          </div>
          <div>
            <h1>{locationName || 'Cocina'}</h1>
            <small>{orders.length} órdenes activas</small>
          </div>
        </div>
        <div className="topbar-actions">
          <span className="order-count-badge">{orders.length}</span>
          <div className="status-dot" />
          {(user?.role === 'ADMIN' || user?.role === 'OWNER') && <button className="btn-logout" onClick={() => navigate('/inventario')}><PackageOpen size={15}/> Inventario</button>}
          {ownerInspection ? (
            <button className="btn-logout" onClick={returnToBranches}>Volver a sucursales</button>
          ) : (
            <button className="btn-logout" onClick={() => { logout(); navigate('/login'); }}>Salir</button>
          )}
        </div>
      </div>

      {ownerInspection && <div className="owner-readonly-banner">Administrando {locationName} con permisos de administrador de esta sucursal.</div>}

      <div className="filter-bar">
        {['all', 'RECEIVED', 'PREPARING', 'READY'].map((f) => (
          <button
            key={f}
            className={`filter-btn ${filter === f ? 'active' : ''}`}
            onClick={() => setFilter(f)}
          >
            {f === 'all' ? 'Todas' : STATUS_LABELS[f]}
          </button>
        ))}
      </div>

      <div className="orders-list">
        {loading ? (
          <div className="loading"><div className="spinner" /></div>
        ) : filtered.length === 0 ? (
          <div className="empty">No hay órdenes{filter !== 'all' ? ' con este estado' : ''}</div>
        ) : (
          filtered.map((order) => (
            <div key={order.id} className={`order-card kitchen-ticket status-${order.status}`}>
              {recentlyUpdatedOrderIds.has(order.id) && <div className="kitchen-added-alert" role="status" aria-live="assertive"><span aria-hidden="true">!</span><div><strong>NUEVO PEDIDO · PENDIENTE DE COCINA</strong><small>Se agregaron productos a este pedido. Prepara las líneas marcadas y luego inicia la preparación.</small></div></div>}
              <button className="order-header" aria-expanded={expandedIds.has(order.id)} onClick={() => setExpandedIds((current) => {
                const next = new Set(current);
                if (next.has(order.id)) next.delete(order.id); else next.add(order.id);
                return next;
              })}>
                <span className="order-id">#{order.id.slice(0, 8)}</span>
                <span className="order-customer">{order.customer_name || ''}</span>
                <span className="kitchen-item-count">{order.items?.reduce((total, item) => total + item.quantity, 0) || 0} productos</span>
                <span className="order-time">{getTimeAgo(order.created_at)}</span>
                <span className={`order-status ${order.status}`}>{STATUS_LABELS[order.status]}</span>
                <span className={`accordion-arrow ${expandedIds.has(order.id) ? 'open' : ''}`}>
                  <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.5" strokeLinecap="round" strokeLinejoin="round">
                    <polyline points="6 9 12 15 18 9" />
                  </svg>
                </span>
              </button>

              <div className={`order-body ${expandedIds.has(order.id) ? 'open' : ''}`}>
                <div className="order-inner">
                  <div className="order-waiter">
                    <span className="waiter-name">Tomado por {order.waiter_name}</span>
                  </div>
                  {order.notes && <div className="kitchen-order-note"><span>NOTA DEL PEDIDO</span><p>{order.notes}</p></div>}
                  <div className="order-items">
                    {order.items?.map((item) => (
                      <div key={item.id} className="order-item">
                        <span className="oi-qty">×{item.quantity}</span>
                        <div className="oi-name">
                          {item.product_name}
                          {newItemIds.has(item.id) && <span className="kitchen-new-item-badge">NUEVO · PENDIENTE</span>}
                          {item.notes && <span className="oi-notes"><b>DETALLE</b>{item.notes}</span>}
                        </div>
                      </div>
                    ))}
                  </div>
                  <div className="order-actions">
                    {order.status === 'RECEIVED' && (
                      <button className="action-btn receive" disabled={Boolean(updatingOrderId)} onClick={() => changeStatus(order.id, 'PREPARING')}>
                        {updatingOrderId === order.id ? 'ACTUALIZANDO…' : 'INICIAR PREPARACIÓN'}
                      </button>
                    )}
                    {order.status === 'PREPARING' && (
                      <button className="action-btn dispatch" disabled={Boolean(updatingOrderId)} onClick={() => changeStatus(order.id, 'READY')}>
                        {updatingOrderId === order.id ? 'ACTUALIZANDO…' : 'DESPACHADO · AVISAR MESERO'}
                      </button>
                    )}
                    <button className="action-btn cancel" disabled={Boolean(updatingOrderId)} onClick={() => cancelOrder(order.id)}>
                      ANULAR
                    </button>
                  </div>
                </div>
              </div>
            </div>
          ))
        )}
      </div>
    </div>
  );
}
