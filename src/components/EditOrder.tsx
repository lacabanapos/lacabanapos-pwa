import { useState } from 'react';
import { Minus, Plus, Search, Trash2, Undo2, X } from 'lucide-react';
import { callCloud, getOperatorToken } from '../lib/cloud';
import { confirmAction, notify } from './Feedback';
import type { Order, Product } from '../types';

type Line = { key: string; itemId?: string; productId?: string; name: string; price: number; was: number; qty: number; note: string; noteWas: string; locked: boolean };
const money = (cents: number) => `$${(Number(cents || 0) / 100).toFixed(2)}`;

/** Corrige un pedido ya enviado: cocina, asador y caja reciben solo la diferencia. */
export default function EditOrder({ order, products, onClose, onSaved }: { order: Order; products: Product[]; onClose: () => void; onSaved: () => void }) {
  const [operationId, setOperationId] = useState(() => crypto.randomUUID());
  const [saving, setSaving] = useState(false);
  const [query, setQuery] = useState('');
  const [lines, setLines] = useState<Line[]>(() => (order.items || []).map(item => ({
    key: item.id, itemId: item.id, name: item.product_name, price: Number(item.unit_price_cents || 0), was: item.quantity, qty: item.quantity,
    note: item.notes || '', noteWas: item.notes || '', locked: item.prep_status === 'READY' || item.prep_status === 'SERVED',
  })));
  // Cada cambio es una operación nueva; reintentar la misma no la repite.
  const change = (key: string, patch: Partial<Line>) => { setOperationId(crypto.randomUUID()); setLines(current => current.map(line => line.key === key ? { ...line, ...patch } : line)); };
  const add = (product: Product) => {
    setOperationId(crypto.randomUUID());
    setLines(current => [...current, { key: crypto.randomUUID(), productId: product.id, name: product.name, price: product.price_cents, was: 0, qty: 1, note: '', noteWas: '', locked: false }]);
    setQuery('');
  };
  const dropNew = (key: string) => { setOperationId(crypto.randomUUID()); setLines(current => current.filter(line => line.key !== key)); };
  const changed = lines.filter(line => !line.itemId || line.qty !== line.was || line.note.trim() !== line.noteWas.trim());
  const left = lines.some(line => line.qty > 0);
  const total = lines.reduce((sum, line) => sum + line.price * line.qty, 0);
  const found = query.trim() ? products.filter(product => product.name.toLowerCase().includes(query.trim().toLowerCase())).slice(0, 8) : [];

  const close = async () => {
    if (saving) return;
    if (changed.length && !await confirmAction({ title: '¿Salir sin guardar?', message: 'El pedido queda como estaba.', confirmText: 'Salir', danger: true })) return;
    onClose();
  };
  const save = async () => {
    setSaving(true);
    try {
      await callCloud('pos_edit_order', { p_token: getOperatorToken(), p_order_id: order.id, p_operation_id: operationId,
        p_changes: changed.map(line => line.itemId ? { order_item_id: line.itemId, was: line.was, quantity: line.qty, notes: line.note.trim() } : { product_id: line.productId, quantity: line.qty, notes: line.note.trim() }) });
      notify('Pedido corregido. Cocina y caja ya lo ven.');
      onSaved();
    } catch (error: any) { notify(error?.message || 'No se pudo guardar. Inténtalo de nuevo.', 'error'); setSaving(false); }
  };

  return <div className="overlay open" onClick={event => { if (event.target === event.currentTarget) void close(); }}>
    <div className="sheet" role="dialog" aria-modal="true" aria-label="Editar pedido">
      <div className="sheet-head"><h2>Editar pedido de {order.customer_name || 'cliente'}</h2><button className="icon-btn" onClick={() => void close()} aria-label="Cerrar"><X size={20} /></button></div>
      <div className="sheet-body">
        {lines.map(line => <div key={line.key} className={`cart-item ${line.qty === 0 ? 'edit-removed' : ''}`}>
          <div className="cart-row">
            <div className="ci-info"><div className="ci-name">{line.name}{!line.itemId && <span className="edit-new">Nuevo</span>}</div><div className="ci-price">{line.locked ? 'Ya salió de cocina: para quitarlo, pide en caja' : line.qty === 0 ? 'Se quitará del pedido' : `${money(line.price)} c/u`}</div></div>
            {line.qty === 0
              ? <button className="ui-btn" onClick={() => change(line.key, { qty: line.was })}><Undo2 size={16} /> Dejar</button>
              : <div className="qty-ctrl">
                <button className={`qty-btn ${line.qty <= 1 ? 'del' : ''}`} disabled={line.locked && line.qty <= line.was} onClick={() => !line.itemId && line.qty <= 1 ? dropNew(line.key) : change(line.key, { qty: line.qty - 1 })} aria-label={line.qty <= 1 ? `Quitar ${line.name}` : `Uno menos de ${line.name}`}>{line.qty <= 1 ? <Trash2 size={18} /> : <Minus size={18} />}</button>
                <span className="qty-val">{line.qty}</span>
                <button className="qty-btn" onClick={() => change(line.key, { qty: Math.min(100, line.qty + 1) })} aria-label={`Uno más de ${line.name}`}><Plus size={18} /></button>
              </div>}
          </div>
          {line.qty > 0 && !line.locked && <textarea className="ci-note-input" rows={1} maxLength={500} aria-label={`Detalle de ${line.name}`} placeholder="Detalle para cocina" value={line.note} onChange={event => change(line.key, { note: event.target.value })} />}
        </div>)}
        <div className="edit-add">
          <label className="search-field"><Search size={18} /><input type="search" placeholder="Agregar otro producto" aria-label="Agregar otro producto" value={query} onChange={event => setQuery(event.target.value)} autoComplete="off" /></label>
          {query.trim() && (found.length ? <div className="edit-results">{found.map(product => <button key={product.id} onClick={() => add(product)}><span>{product.name}</span><b>{money(product.price_cents)}</b><Plus size={17} /></button>)}</div> : <p className="ci-price">Nada en el menú coincide.</p>)}
        </div>
      </div>
      <div className="sheet-footer">
        <div className="sheet-total"><span>{left ? 'Nuevo total' : 'No puede quedar vacío: usa Anular'}</span><span className="amount">{money(total)}</span></div>
        <div className="sheet-buttons"><button className="ui-btn" onClick={() => void close()} disabled={saving}>Cancelar</button><button className="ui-btn success" onClick={() => void save()} disabled={saving || !changed.length || !left}>{saving ? 'Guardando…' : 'Guardar cambios'}</button></div>
      </div>
    </div>
  </div>;
}
