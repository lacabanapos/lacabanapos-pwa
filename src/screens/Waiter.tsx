import { useState, useEffect, useRef } from 'react';
import { useAuth } from '../lib/auth';
import { callCloud } from '../lib/cloud';
import { confirmAction, notify } from '../components/Feedback';
import { OfflineBanner, TopBar } from '../components/Shell';
import EditOrder from '../components/EditOrder';
import { getOperatorToken } from '../lib/auth';
import { Product, Order, CartItem, Category } from '../types';
import { useNavigate } from 'react-router-dom';
import { BellRing, Flame, History, Minus, Pencil, Plus, ReceiptText, Search, Trash2, UtensilsCrossed, X } from 'lucide-react';

const money = (cents: number) => `$${(Number(cents || 0) / 100).toFixed(2)}`;
/** La nota viaja con el producto: la ven cocina y la comanda del asador. */
const kitchenNote = (item: CartItem) => {
  const note = item.notes.trim();
  return (item.grill ? `Al asador${note ? `: ${note}` : ''}` : note).slice(0, 500);
};
const DRAFT_KEY = 'pwa_waiter_draft_v1';
/** Lo que el mesero estaba armando sobrevive a una recarga o a volver a ingresar. */
function readDraft(userId?: string) {
  try { const draft = JSON.parse(localStorage.getItem(DRAFT_KEY) || 'null'); return draft?.userId === userId && Date.now() - draft.savedAt < 3 * 3600_000 ? draft : null; } catch { return null; }
}

const STATUS_LABELS: Record<string, string> = {
  RECEIVED: 'Recibido',
  PREPARING: 'Preparando',
  READY: 'Despachado',
  SERVED: 'Servido',
  CANCELLED: 'Anulado',
};

export default function Waiter() {
  const { user, locationId, locationName } = useAuth();
  const navigate = useNavigate();

  const [draft] = useState(() => readDraft(user?.id));
  const [loadError, setLoadError] = useState('');
  const [tab, setTab] = useState<'menu' | 'orders' | 'history'>('menu');
  const [products, setProducts] = useState<Product[]>([]);
  const [categories, setCategories] = useState<Category[]>([]);
  const [selectedCat, setSelectedCat] = useState<string>('all');
  const [searchQuery, setSearchQuery] = useState('');
  const [cart, setCart] = useState<CartItem[]>(draft?.cart || []);
  const [customerName, setCustomerName] = useState<string>(draft?.customerName || '');
  const [customerNameError, setCustomerNameError] = useState('');
  const [orderNotes, setOrderNotes] = useState<string>(draft?.orderNotes || '');
  const [cartOpen, setCartOpen] = useState(false);
  const [activeOrders, setActiveOrders] = useState<Order[]>([]);
  const [historyOrders, setHistoryOrders] = useState<Order[]>([]);
  const [loading, setLoading] = useState(true);
  const [sending, setSending] = useState(false);
  const [servingOrderId, setServingOrderId] = useState<string | null>(null);
  const [orderOperationId, setOrderOperationId] = useState<string>(() => draft?.orderOperationId || crypto.randomUUID());
  const [editingOrderId, setEditingOrderId] = useState<string | null>(null);
  const [orderToEdit, setOrderToEdit] = useState<Order | null>(null);
  const [additionOperationId, setAdditionOperationId] = useState(() => crypto.randomUUID());
  const audioCtxRef = useRef<AudioContext | null>(null);
  const knownReadyRef = useRef<Record<string, string>>({});
  const readyBaselineInitializedRef = useRef(false);

  useEffect(() => {
    if (!user || !locationId) {
      navigate('/login');
      return;
    }
    loadData();
    void loadActiveOrders();
    // Keep the waiter updated even while the menu tab is open. A ready signal
    // must not depend on the user staying on the orders screen.
    const poll = window.setInterval(() => { void loadActiveOrders(); }, 4000);
    // Precios y productos cambian en caja: se refrescan al volver a la pantalla y cada 5 minutos.
    const menuPoll = window.setInterval(() => { void loadData(); }, 5 * 60 * 1000);
    const wake = () => { if (document.visibilityState === 'visible') { void loadData(); void loadActiveOrders(); } };
    document.addEventListener('visibilitychange', wake);
    return () => { window.clearInterval(poll); window.clearInterval(menuPoll); document.removeEventListener('visibilitychange', wake); };
  }, [user, locationId]);

  useEffect(() => {
    if (editingOrderId) return;
    if (cart.length || customerName || orderNotes) localStorage.setItem(DRAFT_KEY, JSON.stringify({ userId: user?.id, savedAt: Date.now(), cart, customerName, orderNotes, orderOperationId }));
    else localStorage.removeItem(DRAFT_KEY);
  }, [cart, customerName, orderNotes, orderOperationId, editingOrderId, user?.id]);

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

  async function loadData() {
    if (!locationId) return;
    try {
      const menu = await callCloud<{ products?: any[]; categories?: any[] } | null>('pos_get_menu', {
        p_token: getOperatorToken(), p_location_id: locationId,
      });
      setProducts((menu?.products || []).map((p) => ({ ...p, location_id: locationId })) as Product[]);
      setCategories((menu?.categories || []) as Category[]);
    } catch (err: any) {
      setLoadError(err?.message || 'No se pudo cargar el menú.');
    } finally {
      setLoading(false);
    }
  }

  async function loadActiveOrders() {
    if (!user || !locationId) return;
    try {
      const data = await callCloud<any[]>('pos_get_orders', {
        p_token: getOperatorToken(), p_location_id: locationId, p_scope: 'MINE',
      });
      setLoadError('');
      const orders = ((data || []) as any[]).map((order: any) => ({
        ...order,
        items: order.items || [],
      })) as Order[];
      checkReadyOrders(orders);
      setActiveOrders(orders);
    } catch (err: any) {
      setLoadError(err?.message || 'No se pudieron actualizar tus pedidos.');
    }
  }

  async function loadHistory() {
    if (!user || !locationId) return;
    try {
      const data = await callCloud<any[]>('pos_get_orders', {
        p_token: getOperatorToken(), p_location_id: locationId, p_scope: 'MINE_HISTORY',
      });
      setHistoryOrders(((data || []) as any[]).map((order: any) => ({
        ...order,
        items: order.items || [],
      })) as Order[]);
    } catch (err: any) {
      setLoadError(err?.message || 'No se pudo cargar tu historial.');
    }
  }

  function checkReadyOrders(orders: Order[]) {
    for (const order of orders) {
      if (order.status === 'READY' && knownReadyRef.current[order.id] !== 'READY') {
        if (readyBaselineInitializedRef.current) {
          playReadySound();
          if (navigator.vibrate) navigator.vibrate([90, 50, 90]);
        }
      }
    }
    const map: Record<string, string> = {};
    orders.forEach((o) => { map[o.id] = o.status; });
    knownReadyRef.current = map;
    readyBaselineInitializedRef.current = true;
  }

  function playReadySound() {
    try {
      if (!audioCtxRef.current) audioCtxRef.current = new AudioContext();
      const ctx = audioCtxRef.current;
      const now = ctx.currentTime;
      [784, 1046].forEach((freq, i) => {
        const osc = ctx.createOscillator();
        const gain = ctx.createGain();
        osc.frequency.value = freq;
        gain.gain.setValueAtTime(0.001, now + i * 0.16);
        gain.gain.exponentialRampToValueAtTime(0.15, now + i * 0.16 + 0.02);
        gain.gain.exponentialRampToValueAtTime(0.001, now + i * 0.16 + 0.2);
        osc.connect(gain);
        gain.connect(ctx.destination);
        osc.start(now + i * 0.16);
        osc.stop(now + i * 0.16 + 0.22);
      });
    } catch {}
  }

  function addToCart(product: Product) {
    setCart((prev) => {
      // Keep each tap as its own line so the waiter can describe variants
      // independently (e.g. queso vs. chicharrón). Plain repeated taps still
      // increase quantity on the uncustomized line.
      const plainLine = prev.find((item) => item.id === product.id && !item.notes.trim() && !item.grill);
      if (plainLine) {
        return prev.map((item) => item === plainLine ? { ...item, qty: item.qty + 1 } : item);
      }
      return [...prev, { id: product.id, name: product.name, price_cents: product.price_cents, qty: 1, notes: '' }];
    });
    if (navigator.vibrate) navigator.vibrate(30);
  }

  function updateQty(idx: number, delta: number) {
    setCart((prev) => {
      const next = [...prev];
      next[idx] = { ...next[idx], qty: next[idx].qty + delta };
      if (next[idx].qty <= 0) next.splice(idx, 1);
      return next;
    });
    if (navigator.vibrate) navigator.vibrate(20);
  }

  function setItemNote(idx: number, note: string) {
    setCart((prev) => prev.map((c, i) => i === idx ? { ...c, notes: note } : c));
  }

  function toggleGrill(idx: number) {
    setCart((prev) => prev.map((c, i) => i === idx ? { ...c, grill: !c.grill } : c));
    if (navigator.vibrate) navigator.vibrate(20);
  }

  /** Los asados le llegan solos al asador; el resto, solo si el mesero lo marca. */
  function isGrillProduct(item: CartItem) {
    if (/(^|[^a-záéíóúñ])asad[oa]s?($|[^a-záéíóúñ])/i.test(item.name)) return true;
    const categoryId = products.find((p) => p.id === item.id)?.category_id;
    return /asado|parrilla/i.test(categories.find((c) => c.id === categoryId)?.name || '');
  }

  const cartTotal = cart.reduce((sum, c) => sum + c.price_cents * c.qty, 0);
  const cartCount = cart.reduce((sum, c) => sum + c.qty, 0);

  async function sendOrder() {
    if (!cart.length || !user || !locationId) return;
    if (!editingOrderId && !customerName.trim()) {
      setCustomerNameError('Falta el nombre o la mesa. Escríbelo para enviar.');
      setCartOpen(true);
      return;
    }
    setCustomerNameError('');
    setSending(true);
    try {
      if (editingOrderId) {
        await callCloud('pos_add_items_to_order', {
          p_token: getOperatorToken(),
          p_order_id: editingOrderId,
          p_operation_id: additionOperationId,
          p_items: cart.map((item) => ({ product_id: item.id, quantity: item.qty, notes: kitchenNote(item) })),
        });
        setCart([]);
        setEditingOrderId(null);
        setAdditionOperationId(crypto.randomUUID());
        setCartOpen(false);
        setTab('orders');
        await loadActiveOrders();
        notify('Productos agregados y enviados a cocina.');
        if (navigator.vibrate) navigator.vibrate([100, 50, 100]);
        return;
      }
      const items = cart.map((c) => ({
        product_id: c.id,
        product_name: c.name,
        quantity: c.qty,
        unit_price_cents: c.price_cents,
        unit_price: c.price_cents / 100,
        notes: kitchenNote(c) || null,
      }));

      await callCloud('pos_create_order', {
        p_token: getOperatorToken(),
        p_location_id: locationId,
        p_operation_id: orderOperationId,
        p_customer_name: customerName.trim(),
        p_notes: orderNotes.trim() || null,
        p_items: items,
      });

      setCart([]);
      setCustomerName('');
      setOrderNotes('');
      setOrderOperationId(crypto.randomUUID());
      setCartOpen(false);
      notify('Pedido enviado a cocina.');
      void loadActiveOrders();
      if (navigator.vibrate) navigator.vibrate([100, 50, 100]);
    } catch (err: any) {
      notify(err.message || 'No se pudo enviar el pedido.', 'error');
    } finally {
      setSending(false);
    }
  }

  function startAddingToOrder(order: Order) {
    if (order.status === 'CANCELLED') return;
    setCart([]);
    setOrderNotes('');
    setEditingOrderId(order.id);
    setAdditionOperationId(crypto.randomUUID());
    setTab('menu');
    setCartOpen(false);
  }

  function filteredProducts() {
    let filtered = selectedCat === 'all'
      ? products
      : products.filter((p) => p.category_id === selectedCat);
    if (searchQuery) {
      const q = searchQuery.toLowerCase();
      filtered = filtered.filter((p) => p.name.toLowerCase().includes(q));
    }
    return filtered;
  }

  async function cancelOrder(id: string) {
    const order = activeOrders.find((item) => item.id === id);
    if (!await confirmAction({ title: `¿Anular el pedido de ${order?.customer_name || 'este cliente'}?`, message: 'Cocina dejará de prepararlo. No se puede deshacer.', confirmText: 'Anular pedido', danger: true })) return;
    try {
      await callCloud('pos_cancel_order', { p_token: getOperatorToken(), p_order_id: id });
      notify('Pedido anulado.');
      if (navigator.vibrate) navigator.vibrate([100, 50, 100]);
      loadActiveOrders();
    } catch (err: any) {
      notify(err.message, 'error');
    }
  }

  async function markOrderServed(id: string) {
    if (servingOrderId) return;
    setServingOrderId(id);
    try {
      await callCloud('pos_update_order_status', {
        p_token: getOperatorToken(), p_order_id: id, p_status: 'SERVED',
      });
      if (navigator.vibrate) navigator.vibrate([45, 35, 45]);
      await loadActiveOrders();
      await loadHistory();
    } catch (err: any) {
      notify(err.message || 'No se pudo marcar como servido.', 'error');
    } finally {
      setServingOrderId(null);
    }
  }

  function formatDate(ts: string) {
    if (!ts) return '';
    return new Date(ts).toLocaleDateString('es-EC') + ' ' + new Date(ts).toLocaleTimeString('es-EC', { hour: '2-digit', minute: '2-digit' });
  }

  function elapsed(ts: string) {
    const minutes = Math.max(0, Math.floor((Date.now() - new Date(ts).getTime()) / 60000));
    return minutes < 1 ? 'ahora' : minutes < 60 ? `${minutes} min` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
  }

  const statuses = ['RECEIVED', 'PREPARING', 'READY', 'SERVED'];
  const readyCount = activeOrders.filter((o) => o.status === 'READY').length;
  const editingOrder = activeOrders.find((o) => o.id === editingOrderId);
  const visibleProducts = filteredProducts();
  const cartQty = (id: string) => cart.reduce((sum, item) => sum + (item.id === id ? item.qty : 0), 0);
  const stopEditing = () => { setEditingOrderId(null); setCart([]); setTab('orders'); };
  const discardCart = async () => {
    if (!await confirmAction({ title: '¿Descartar lo que elegiste?', message: `Se quitarán ${cartCount === 1 ? '1 producto' : `${cartCount} productos`} que aún no se envían.`, confirmText: 'Descartar', danger: true })) return;
    setCart([]); setCartOpen(false);
  };

  return (
    <div className="waiter-app">
      <TopBar title={locationName || 'La Cabaña'} subtitle={user?.display_name || user?.username || 'Mesero'} />
      <OfflineBanner />
      {loadError && <div className="notice error" role="alert"><span>{loadError}</span><button className="ui-btn" onClick={() => { void loadData(); void loadActiveOrders(); }}>Reintentar</button></div>}

      <div className="nav-tabs">
        <button className={`nav-tab ${tab === 'menu' ? 'active' : ''}`} onClick={() => setTab('menu')}><UtensilsCrossed size={18} /> Menú</button>
        <button className={`nav-tab ${tab === 'orders' ? 'active' : ''}`} onClick={() => { setTab('orders'); loadActiveOrders(); }}><ReceiptText size={18} /> Pedidos{readyCount > 0 && <span className="ready-tab-count" aria-label={`${readyCount} listos para servir`}>{readyCount}</span>}</button>
        <button className={`nav-tab ${tab === 'history' ? 'active' : ''}`} onClick={() => { setTab('history'); loadHistory(); }}><History size={18} /> Historial</button>
      </div>

      {tab === 'menu' && (
        <div className="tab-content active">
          {editingOrderId ? (
            <div className="editing-banner">
              <span>Agregando a <b>{editingOrder?.customer_name || `#${editingOrderId.slice(0, 8)}`}</b><small>Solo lo nuevo se envía a cocina.</small></span>
              <button className="ui-btn" onClick={stopEditing}>Cancelar</button>
            </div>
          ) : <div className="cliente-bar">
            <label htmlFor="waiter-customer-name">Pedido para</label>
            <input id="waiter-customer-name" type="text" maxLength={100} aria-required="true" aria-invalid={Boolean(customerNameError)} placeholder="Mesa 4, Carolina, para llevar" value={customerName} onChange={(e) => { setCustomerName(e.target.value); if (e.target.value.trim()) setCustomerNameError(''); }} autoComplete="off" />
          </div>}
          <div className="search-bar">
            <label className="search-field"><Search size={18} /><input type="search" placeholder="Buscar en el menú" aria-label="Buscar en el menú" value={searchQuery} onChange={(e) => setSearchQuery(e.target.value)} autoComplete="off" /></label>
          </div>
          <div className="cats">
            <button className={`cat ${selectedCat === 'all' ? 'active' : ''}`} onClick={() => setSelectedCat('all')}>Todos</button>
            {categories.map((c) => (
              <button key={c.id} className={`cat ${c.id === selectedCat ? 'active' : ''}`} onClick={() => setSelectedCat(c.id)}>{c.name}</button>
            ))}
          </div>
          <div className={`products ${cart.length ? 'with-cart' : ''}`}>
            {loading ? (
              <div className="loading"><div className="spinner" /></div>
            ) : visibleProducts.length === 0 ? (
              <div className="empty">{searchQuery ? `Nada en el menú coincide con “${searchQuery}”.` : 'No hay productos en esta categoría.'}</div>
            ) : (
              visibleProducts.map((p) => {
                const inCart = cartQty(p.id);
                return <button key={p.id} type="button" className={`prod ${inCart ? 'in-cart' : ''}`} onClick={() => addToCart(p)} aria-label={`Agregar ${p.name}, ${money(p.price_cents)}${inCart ? `. Ya llevas ${inCart}` : ''}`}>
                  <span className="prod-name">{p.name}</span>
                  <span className="prod-foot"><span className="prod-price">{money(p.price_cents)}</span>{inCart ? <span className="prod-count">{inCart}</span> : <Plus size={18} aria-hidden="true" />}</span>
                </button>;
              })
            )}
          </div>
          {cart.length > 0 && (
            <button className="cart-bar" onClick={() => setCartOpen(true)}>
              <span className="cart-badge">{cartCount}</span>
              <span>Ver pedido</span>
              <b>{money(cartTotal)}</b>
            </button>
          )}
        </div>
      )}

      {tab === 'orders' && (
        <div className="tab-content active">
          <div className="orders-scroll">
            {activeOrders.length === 0 ? (
              <div className="empty big"><ReceiptText size={34} />No tienes pedidos abiertos. Los que envíes a cocina aparecen aquí.</div>
            ) : (
              [...activeOrders].sort((a, b) => Number(b.status === 'READY') - Number(a.status === 'READY')).map((o) => {
                const currentIdx = statuses.indexOf(o.status);
                return (
                  <article key={o.id} className={`order-card card-${o.status}`}>
                    <div className="order-head waiter-order-head">
                      <span className="order-customer">{o.customer_name || 'Pedido sin nombre'}</span>
                      <span className={`order-status ${o.status}`}>{STATUS_LABELS[o.status]}</span>
                    </div>
                    <div className="order-meta"><span>#{o.id.slice(0, 8)}</span><span>{elapsed(o.created_at)}</span></div>
                    <div className="progress" role="img" aria-label={`Estado: ${STATUS_LABELS[o.status]}`}>
                      {statuses.map((s, j) => <i key={s} className={j <= currentIdx ? 'done' : ''} />)}
                    </div>
                    {o.status === 'READY' && <div className="order-ready-callout"><BellRing size={18} /> Cocina ya lo despachó. Puedes servirlo.</div>}
                    <ul className="line-list">
                      {o.items?.map((it) => <li key={it.id}>
                        <b>{it.quantity}</b>
                        <span>{it.product_name}{it.notes && <small>{it.notes}</small>}</span>
                        {it.prep_status && it.prep_status !== o.status && <em className={it.prep_status}>{it.prep_status === 'RECEIVED' ? 'En espera' : STATUS_LABELS[it.prep_status]}</em>}
                      </li>)}
                    </ul>
                    <div className="card-actions">
                      {o.status === 'READY' && <button className="ui-btn success wide" disabled={servingOrderId === o.id} onClick={() => void markOrderServed(o.id)}>{servingOrderId === o.id ? 'Actualizando…' : 'Marcar servido'}</button>}
                      <button className="ui-btn outline" onClick={() => startAddingToOrder(o)}><Plus size={17} /> Agregar</button>
                      <button className="ui-btn outline" onClick={() => setOrderToEdit(o)}><Pencil size={16} /> Editar</button>
                      {(o.status === 'RECEIVED' || o.status === 'PREPARING') && <button className="ui-btn quiet-danger" onClick={() => cancelOrder(o.id)}>Anular</button>}
                    </div>
                  </article>
                );
              })
            )}
          </div>
        </div>
      )}

      {tab === 'history' && (
        <div className="tab-content active">
          <div className="orders-scroll">
            {historyOrders.length === 0 ? (
              <div className="empty big"><History size={34} />Aquí verás tus últimos 50 pedidos.</div>
            ) : (
              historyOrders.map((o) => (
                <article key={o.id} className={`order-card card-${o.status}`}>
                  <div className="order-head waiter-order-head">
                    <span className="order-customer">{o.customer_name}</span>
                    <span className={`order-status ${o.status}`}>{STATUS_LABELS[o.status]}</span>
                  </div>
                  <div className="order-meta"><span>#{o.id.slice(0, 8)}</span><span>{formatDate(o.created_at)}</span></div>
                  <ul className="line-list">{o.items?.map((it) => <li key={it.id}><b>{it.quantity}</b><span>{it.product_name}</span></li>)}</ul>
                </article>
              ))
            )}
          </div>
        </div>
      )}

      {orderToEdit && <EditOrder order={orderToEdit} products={products} onClose={() => setOrderToEdit(null)} onSaved={() => { setOrderToEdit(null); void loadActiveOrders(); }} />}

      {cartOpen && (
        <div className="overlay open" onClick={(e) => { if (e.target === e.currentTarget) setCartOpen(false); }}>
          <div className="sheet" role="dialog" aria-modal="true" aria-label="Pedido">
            <div className="sheet-head">
              <h2>{editingOrderId ? `Agregar a ${editingOrder?.customer_name || 'pedido'}` : 'Revisar pedido'}</h2>
              <button className="icon-btn" onClick={() => setCartOpen(false)} aria-label="Cerrar"><X size={20} /></button>
            </div>
            <div className="sheet-body">
              {!editingOrderId && <label className="order-identifier-field" htmlFor="waiter-order-identifier">
                <span>Pedido para</span>
                <input id="waiter-order-identifier" type="text" maxLength={100} aria-required="true" aria-invalid={Boolean(customerNameError)} value={customerName} onChange={(e) => { setCustomerName(e.target.value); if (e.target.value.trim()) setCustomerNameError(''); }} placeholder="Mesa 4, Carolina, para llevar" autoComplete="off" />
                {!customerName.trim() && <small role={customerNameError ? 'alert' : undefined}>{customerNameError || 'Escríbelo para que cocina y caja sepan de quién es.'}</small>}
              </label>}
              {cart.length === 0 ? (
                <div className="empty">No has elegido productos.</div>
              ) : (
                cart.map((item, i) => (
                  <div key={`${item.id}-${i}`} className="cart-item">
                    <div className="cart-row">
                      <div className="ci-info"><div className="ci-name">{item.name}</div><div className="ci-price">{money(item.price_cents)} c/u</div></div>
                      <div className="qty-ctrl">
                        <button className={`qty-btn ${item.qty <= 1 ? 'del' : ''}`} onClick={() => updateQty(i, -1)} aria-label={item.qty <= 1 ? `Quitar ${item.name}` : `Uno menos de ${item.name}`}>{item.qty <= 1 ? <Trash2 size={18} /> : <Minus size={18} />}</button>
                        <span className="qty-val">{item.qty}</span>
                        <button className="qty-btn" onClick={() => updateQty(i, 1)} aria-label={`Uno más de ${item.name}`}><Plus size={18} /></button>
                      </div>
                    </div>
                    {isGrillProduct(item)
                      ? <div className="ci-grill-auto"><Flame size={16} aria-hidden="true" /> Va al asador</div>
                      : <button type="button" className={`ci-grill ${item.grill ? 'on' : ''}`} aria-pressed={Boolean(item.grill)} onClick={() => toggleGrill(i)}><Flame size={17} aria-hidden="true" /> {item.grill ? 'Va al asador' : 'Mandar al asador'}</button>}
                    <textarea className="ci-note-input" rows={1} maxLength={480} aria-label={`Detalle para cocina de ${item.name}`} placeholder={item.grill ? 'Qué prepara el asador: carne asada, chuleta…' : 'Detalle para cocina: sin cebolla, término medio…'} value={item.notes} onChange={(e) => setItemNote(i, e.target.value)} />
                  </div>
                ))
              )}
              {!editingOrderId && cart.length > 0 && <label className="order-identifier-field"><span>Nota para todo el pedido (opcional)</span><textarea rows={2} value={orderNotes} onChange={(e) => setOrderNotes(e.target.value)} /></label>}
            </div>
            <div className="sheet-footer">
              <div className="sheet-total"><span>{editingOrderId ? 'Se suma a la cuenta' : 'Total'}</span><span className="amount">{money(cartTotal)}</span></div>
              <div className="sheet-buttons">
                <button className="ui-btn quiet-danger" onClick={() => void discardCart()} disabled={!cart.length || sending}>Descartar</button>
                <button className="ui-btn success" onClick={sendOrder} disabled={sending || !cart.length}>{sending ? 'Enviando…' : 'Enviar a cocina'}</button>
              </div>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
