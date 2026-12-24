import { useState, useEffect, useRef } from 'react';
import { getOperatorToken, useAuth } from '../lib/auth';
import { callCloud } from '../lib/cloud';
import { confirmAction, notify } from '../components/Feedback';
import { AdminNav, OfflineBanner, TopBar } from '../components/Shell';
import { Order } from '../types';
import { useNavigate } from 'react-router-dom';
import { ChefHat, ChevronDown, TriangleAlert, UserRound } from 'lucide-react';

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
  const { user, locationId, locationName } = useAuth();
  const navigate = useNavigate();
  const [orders, setOrders] = useState<Order[]>([]);
  const [filter, setFilter] = useState('all');
  const [expandedIds, setExpandedIds] = useState<Set<string>>(new Set());
  const [recentlyUpdatedOrderIds, setRecentlyUpdatedOrderIds] = useState<Set<string>>(new Set());
  const [newItemIds, setNewItemIds] = useState<Set<string>>(new Set());
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState('');
  const [updatingOrderId, setUpdatingOrderId] = useState<string | null>(null);
  const updatingOrderIdRef = useRef<string | null>(null);
  const knownOrdersRef = useRef<Set<string>>(new Set());
  const knownItemIdsRef = useRef<Map<string, Set<string>>>(new Map());
  const knownChangesRef = useRef<Map<string, number>>(new Map());
  const orderBaselineInitializedRef = useRef(false);
  const audioCtxRef = useRef<AudioContext | null>(null);

  useEffect(() => {
    if (!user || !locationId) {
      navigate('/login');
      return;
    }
    loadOrders();
    const poll = window.setInterval(() => void loadOrders(), 4000);
    // Al volver a encender la pantalla se consulta al instante.
    const wake = () => { if (document.visibilityState === 'visible') void loadOrders(); };
    document.addEventListener('visibilitychange', wake);
    return () => { window.clearInterval(poll); document.removeEventListener('visibilitychange', wake); };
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
      const data = await callCloud<any[]>('pos_get_orders', {
        p_token: getOperatorToken(), p_location_id: locationId, p_scope: 'KITCHEN',
      });
      setLoadError('');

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
    } catch (err: any) {
      setLoadError(err?.message || 'No se pudieron actualizar los pedidos.');
    } finally {
      setLoading(false);
    }
  }

  function checkNewOrders(newOrders: Order[]) {
    const addedItemIds = new Set<string>();
    const updatedOrderIds = new Set<string>();
    const currentItemIds = new Map<string, Set<string>>();
    let hasNewOrder = false;
    let hasEdits = false;
    for (const order of newOrders) {
      if (order.status === 'RECEIVED' && !knownOrdersRef.current.has(order.id)) {
        if (orderBaselineInitializedRef.current) {
          hasNewOrder = true;
        }
      }
      const edits = order.kitchen_changes?.length || 0;
      if (edits > (knownChangesRef.current.get(order.id) || 0)) { hasEdits = true; updatedOrderIds.add(order.id); }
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
    knownChangesRef.current = new Map(newOrders.map((o) => [o.id, o.kitchen_changes?.length || 0]));
    knownItemIdsRef.current = currentItemIds;
    if (orderBaselineInitializedRef.current && (hasNewOrder || hasEdits || addedItemIds.size > 0)) {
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
      await callCloud('pos_update_order_status', {
        p_token: getOperatorToken(), p_order_id: id,
        p_status: status,
      });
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
      notify(err.message || 'No se pudo actualizar el pedido.', 'error');
    } finally {
      updatingOrderIdRef.current = null;
      setUpdatingOrderId(null);
    }
  }

  async function cancelOrder(id: string) {
    const order = orders.find((item) => item.id === id);
    if (!await confirmAction({ title: `¿Anular el pedido de ${order?.customer_name || 'este cliente'}?`, message: 'Desaparece de cocina y de caja. No se puede deshacer.', confirmText: 'Anular pedido', danger: true })) return;
    try {
      await callCloud('pos_cancel_order', { p_token: getOperatorToken(), p_order_id: id });
      notify('Pedido anulado.');
      if (navigator.vibrate) navigator.vibrate([100, 50, 100]);
      loadOrders();
    } catch (err: any) {
      notify(err.message, 'error');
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
      <TopBar title={locationName || 'Cocina'} subtitle={loadError ? 'Sin actualizar' : orders.length === 1 ? '1 pedido activo' : `${orders.length} pedidos activos`} />
      <OfflineBanner />
      {loadError && <div className="notice error" role="alert"><span>{loadError}</span><button className="ui-btn" onClick={() => void loadOrders()}>Reintentar</button></div>}

      <div className="filter-bar">
        {['all', 'RECEIVED', 'PREPARING', 'READY'].map((f) => (
          <button
            key={f}
            className={`filter-btn ${filter === f ? 'active' : ''}`}
            onClick={() => setFilter(f)}
          >
            {f === 'all' ? 'Todos' : STATUS_LABELS[f]}
            <span className="count">{f === 'all' ? orders.length : orders.filter((o) => o.status === f).length}</span>
          </button>
        ))}
      </div>

      <div className="orders-list">
        {loading ? (
          <div className="loading"><div className="spinner" /></div>
        ) : filtered.length === 0 ? (
          <div className="empty big"><ChefHat size={34} />{filter !== 'all' ? 'No hay pedidos con este estado.' : 'Todo al día. Los pedidos nuevos aparecen aquí con un aviso de sonido.'}</div>
        ) : (
          filtered.map((order) => (
            <div key={order.id} className={`order-card kitchen-ticket status-${order.status}`}>
              {Boolean(order.kitchen_changes?.length) && <div className="kitchen-added-alert" role="status" aria-live="assertive"><TriangleAlert size={24} aria-hidden="true" /><div><strong>Cambiaron el pedido</strong>{order.kitchen_changes!.map((change, index) => <small key={index}>{change}</small>)}</div></div>}
              {recentlyUpdatedOrderIds.has(order.id) && <div className="kitchen-added-alert" role="status" aria-live="assertive"><TriangleAlert size={24} aria-hidden="true" /><div><strong>Agregaron productos</strong><small>Prepara solo las líneas marcadas como nuevas.</small></div></div>}
              <button className="order-header" aria-expanded={expandedIds.has(order.id)} onClick={() => setExpandedIds((current) => {
                const next = new Set(current);
                if (next.has(order.id)) next.delete(order.id); else next.add(order.id);
                return next;
              })}>
                <span className="order-id">#{order.id.slice(0, 8)}</span>
                <span className="order-customer">{order.customer_name || ''}</span>
                <span className="kitchen-item-count">{((n) => `${n} ${n === 1 ? 'producto' : 'productos'}`)(order.items?.reduce((total, item) => total + item.quantity, 0) || 0)}</span>
                <span className={`order-time ${order.status !== 'READY' && Date.now() - new Date(order.created_at).getTime() > 1200000 ? 'late' : ''}`}>{getTimeAgo(order.created_at)}</span>
                <span className={`order-status ${order.status}`}>{STATUS_LABELS[order.status]}</span>
                <span className={`accordion-arrow ${expandedIds.has(order.id) ? 'open' : ''}`}>
                  <ChevronDown size={20} />
                </span>
              </button>

              <div className={`order-body ${expandedIds.has(order.id) ? 'open' : ''}`}>
                <div className="order-inner">
                  <div className="order-waiter">
                    <span className="waiter-name"><UserRound size={15} /> Tomado por {order.waiter_name}</span>
                  </div>
                  {order.notes && <div className="kitchen-order-note"><span>Nota del pedido</span><p>{order.notes}</p></div>}
                  <div className="order-items">
                    {order.items?.map((item) => (
                      <div key={item.id} className="order-item">
                        <span className="oi-qty">×{item.quantity}</span>
                        <div className="oi-name">
                          {item.product_name}
                          {newItemIds.has(item.id) && <span className="kitchen-new-item-badge">Nuevo</span>}
                          {item.notes && <span className="oi-notes"><b>Detalle</b>{item.notes}</span>}
                        </div>
                      </div>
                    ))}
                  </div>
                  <div className="order-actions">
                    {order.status === 'RECEIVED' && (
                      <button className="action-btn receive" disabled={Boolean(updatingOrderId)} onClick={() => changeStatus(order.id, 'PREPARING')}>
                        {updatingOrderId === order.id ? 'Actualizando…' : 'Empezar a preparar'}
                      </button>
                    )}
                    {order.status === 'PREPARING' && (
                      <button className="action-btn dispatch" disabled={Boolean(updatingOrderId)} onClick={() => changeStatus(order.id, 'READY')}>
                        {updatingOrderId === order.id ? 'Actualizando…' : 'Listo · avisar al mesero'}
                      </button>
                    )}
                    {(order.status === 'RECEIVED' || order.status === 'PREPARING') && <button className="action-btn cancel" disabled={Boolean(updatingOrderId)} onClick={() => cancelOrder(order.id)}>
                      Anular
                    </button>}
                  </div>
                </div>
              </div>
            </div>
          ))
        )}
      </div>
      <AdminNav />
    </div>
  );
}
