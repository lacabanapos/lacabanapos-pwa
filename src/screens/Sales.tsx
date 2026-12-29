import { Fragment, useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ChevronDown, RefreshCw, RotateCcw, Search, Trash2 } from 'lucide-react';
import { confirmAction, notify } from '../components/Feedback';
import { useAuth } from '../lib/auth';
import { callCloud, getOperatorToken } from '../lib/cloud';
import { AdminNav, OfflineBanner, TopBar } from '../components/Shell';

type Report = {
  tickets: number; gross_cents: number; cash_cents: number; transfer_cents: number; transfer_banks?: { bank: string | null; count: number; total_cents: number }[];
  refund_cents: number; refund_count: number; expense_cents: number; meal_cents: number; extra_cents: number;
  cancelled_count: number; cancelled?: { id: string; removed_at: string | null; removed_by: string | null; at: string; customer_name: string; total_cents: number; delivered: boolean; reason: string | null; by: string | null }[]; pending: { count: number; total_cents: number };
  days: { date: string; tickets: number; total_cents: number }[];
  hours: { hour: number; tickets: number; total_cents: number }[];
  products: { name: string; quantity: number; total_cents: number }[];
  waiters: { name: string; orders: number; total_cents: number }[];
  turns?: Turn[];
  open_session: null | { opened_at: string; opened_by: string; shift: string; expected_cash_cents: number };
};
type Turn = { id: string; shift: string; opened_at: string; closed_at: string | null; opened_by: string; closed_by: string | null; tickets: number; total_cents: number };
type TicketRow = {
  cash_session_id?: string | null;
  id: string; code: string; payment_method: string; transfer_bank?: string | null; total_cents: number; paid_at: string; customer_name: string;
  waiter_name: string; cashier: string; refund_reason: string | null;
  items: { name: string; quantity: number; total_cents: number; notes?: string }[];
};
type TicketPage = { total: number; total_cents: number; rows: TicketRow[] };
type RangeKey = 'today' | 'yesterday' | 'week' | 'month' | 'custom';

const ZONE = 'America/Guayaquil';
const PAGE = 40;
const money = (cents: number) => `$${(Number(cents || 0) / 100).toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
const today = () => new Intl.DateTimeFormat('en-CA', { timeZone: ZONE }).format(new Date());
const shift = (date: string, days: number) => { const d = new Date(`${date}T12:00:00Z`); d.setUTCDate(d.getUTCDate() + days); return d.toISOString().slice(0, 10); };
const dayLabel = (date: string, options: Intl.DateTimeFormatOptions) => new Date(`${date}T12:00:00Z`).toLocaleDateString('es-EC', { timeZone: 'UTC', ...options });
const time = (iso: string) => new Date(iso).toLocaleTimeString('es-EC', { timeZone: ZONE, hour: '2-digit', minute: '2-digit' });
const hourLabel = (hour: number) => `${hour % 12 || 12} ${hour < 12 ? 'a. m.' : 'p. m.'}`;
const plural = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;
const BANKS: Record<string, string> = { PICHINCHA: 'Pichincha', GUAYAQUIL: 'Guayaquil', PACIFICO: 'Pacífico', OTRO: 'Otro banco' };
const turnName = (turn: Turn) => turn.shift === 'MANANA' ? 'Mañana' : turn.shift === 'TARDE' ? 'Tarde' : 'Turno';
const turnHours = (turn: Turn) => `${time(turn.opened_at)} – ${turn.closed_at ? time(turn.closed_at) : 'ahora'}`;
const methodName = (method: string, bank?: string | null) => method === 'CASH' ? 'Efectivo' : method === 'TRANSFER' ? `Transferencia${bank ? ` ${bank === 'OTRO' ? 'otro banco' : BANKS[bank] || bank}` : ''}` : 'Otro';

export default function Sales() {
  const { locationId, locationName, ownerInspection } = useAuth();
  const [rangeKey, setRangeKey] = useState<RangeKey>('today');
  const [customFrom, setCustomFrom] = useState(shift(today(), -6));
  const [customTo, setCustomTo] = useState(today());
  const [report, setReport] = useState<Report | null>(null);
  const [page, setPage] = useState<TicketPage | null>(null);
  const [view, setView] = useState<'tickets' | 'products' | 'waiters' | 'cancelled'>('tickets');
  const [method, setMethod] = useState<'ALL' | 'CASH' | 'TRANSFER'>('ALL');
  const [searchText, setSearchText] = useState('');
  const [search, setSearch] = useState('');
  const [openTicket, setOpenTicket] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadingMore, setLoadingMore] = useState(false);
  const [error, setError] = useState('');
  const [updatedAt, setUpdatedAt] = useState<Date | null>(null);
  const requestRef = useRef(0);
  const [turn, setTurn] = useState<Turn | null>(null);
  const [turns, setTurns] = useState<Turn[]>([]);
  const turnId = turn?.id || null;

  const day = today();
  const { from, to } = useMemo(() => {
    if (rangeKey === 'yesterday') return { from: shift(day, -1), to: shift(day, -1) };
    if (rangeKey === 'week') return { from: shift(day, -6), to: day };
    if (rangeKey === 'month') return { from: `${day.slice(0, 8)}01`, to: day };
    if (rangeKey === 'custom') return customFrom <= customTo ? { from: customFrom, to: customTo } : { from: customTo, to: customFrom };
    return { from: day, to: day };
  }, [rangeKey, customFrom, customTo, day]);

  useEffect(() => { const timer = window.setTimeout(() => setSearch(searchText.trim()), 350); return () => window.clearTimeout(timer); }, [searchText]);

  const load = useCallback(async (quiet = false) => {
    if (!locationId) return;
    const request = ++requestRef.current;
    if (!quiet) setLoading(true);
    const base = { p_token: getOperatorToken(), p_location_id: locationId, ...(turnId ? { p_session_id: turnId } : { p_from: from, p_to: to }) };
    try {
      const [nextReport, nextPage] = await Promise.all([
        callCloud<Report>(turnId ? 'pos_sales_report_turn' : 'pos_sales_report', base),
        callCloud<TicketPage>(turnId ? 'pos_sales_tickets_turn' : 'pos_sales_tickets', { ...base, p_search: search, p_method: method, p_offset: 0, p_limit: PAGE }),
      ]);
      if (request !== requestRef.current) return;
      setReport(nextReport);
      setTurns(current => turnId ? current.map(item => item.id === turnId ? { ...item, total_cents: nextReport.gross_cents, tickets: nextReport.tickets } : item) : nextReport.turns || []);
      // La actualización automática no debe cerrar lo que ya se cargó más abajo.
      setPage(current => quiet && current && current.rows.length > PAGE
        ? { ...nextPage, rows: [...nextPage.rows, ...current.rows.filter(row => !nextPage.rows.some(fresh => fresh.id === row.id))] }
        : nextPage);
      setUpdatedAt(new Date()); setError('');
    } catch (cause: any) {
      if (request === requestRef.current) setError(cause?.message || 'No se pudieron cargar las ventas.');
    } finally { if (request === requestRef.current) setLoading(false); }
  }, [locationId, from, to, turnId, search, method]);

  useEffect(() => { void load(); }, [load]);
  useEffect(() => {
    if (to !== day) return;
    const refresh = () => { if (document.visibilityState === 'visible') void load(true); };
    const timer = window.setInterval(refresh, 30000);
    document.addEventListener('visibilitychange', refresh);
    return () => { window.clearInterval(timer); document.removeEventListener('visibilitychange', refresh); };
  }, [load, to, day]);

  const loadMore = async () => {
    if (!page || !locationId) return;
    setLoadingMore(true);
    try {
      const next = await callCloud<TicketPage>(turnId ? 'pos_sales_tickets_turn' : 'pos_sales_tickets', {
        p_token: getOperatorToken(), p_location_id: locationId, ...(turnId ? { p_session_id: turnId } : { p_from: from, p_to: to }),
        p_search: search, p_method: method, p_offset: page.rows.length, p_limit: PAGE,
      });
      setPage({ ...next, rows: [...page.rows, ...next.rows.filter(row => !page.rows.some(old => old.id === row.id))] });
    } catch (cause: any) { setError(cause?.message || 'No se pudieron cargar más ventas.'); }
    finally { setLoadingMore(false); }
  };

  const [removing, setRemoving] = useState<string | null>(null);
  const setRemoved = async (row: { id: string; customer_name: string }, removed: boolean) => {
    if (removed && !await confirmAction({ title: `¿Eliminar el anulado de ${row.customer_name}?`, message: ownerInspection ? 'Sale de la lista y queda en “Eliminados”.' : 'Ya no saldrá aquí. Solo el dueño podrá verlo o devolverlo.', confirmText: 'Eliminar' })) return;
    setRemoving(row.id);
    try {
      await callCloud('pos_set_cancelled_order_removed', { p_token: getOperatorToken(), p_order_id: row.id, p_removed: removed });
      notify(removed ? 'Eliminado.' : 'Volvió a la lista de anulados.');
      await load(true);
    } catch (cause: any) { notify(cause?.message || 'No se pudo cambiar.', 'error'); }
    finally { setRemoving(null); }
  };

  const singleDay = from === to;
  const cancelledRows = (report?.cancelled || []).filter(row => !row.removed_at);
  // Lo eliminado desaparece para el personal; el dueño lo conserva como control.
  const removedRows = ownerInspection ? (report?.cancelled || []).filter(row => row.removed_at) : [];
  const deliveredCents = [...cancelledRows, ...removedRows].filter(row => row.delivered).reduce((sum, row) => sum + Number(row.total_cents), 0);
  const cancelledItem = (row: NonNullable<Report['cancelled']>[number]) => <li key={row.id} className="cancelled-row">
    <div className="cancelled-main">
      <div><b>{row.customer_name}</b><span>{money(row.total_cents)}</span></div>
      <small>{singleDay ? '' : `${dayLabel(new Intl.DateTimeFormat('en-CA', { timeZone: ZONE }).format(new Date(row.at)), { day: 'numeric', month: 'short' })}, `}{time(row.at)}{row.by ? ` · ${row.by}` : ''}{row.delivered ? ' · ya estaba servido' : ''}{row.reason ? ` · ${row.reason}` : ''}{row.removed_at ? ` · eliminado por ${row.removed_by || 'administración'}` : ''}</small>
    </div>
    <button className="icon-btn" disabled={removing === row.id} onClick={() => void setRemoved(row, !row.removed_at)} aria-label={row.removed_at ? `Devolver a anulados el pedido de ${row.customer_name}` : `Eliminar de la lista el pedido de ${row.customer_name}`}>{row.removed_at ? <RotateCcw size={19} /> : <Trash2 size={19} />}</button>
  </li>;
  const bars = useMemo(() => {
    if (!report) return [];
    if (singleDay) {
      if (!report.hours.length) return [];
      const first = Math.min(...report.hours.map(h => h.hour)), last = Math.max(...report.hours.map(h => h.hour));
      return Array.from({ length: last - first + 1 }, (_, i) => {
        const hour = first + i, row = report.hours.find(h => h.hour === hour);
        return { key: String(hour), short: `${hour % 12 || 12}${hour < 12 ? 'a' : 'p'}`, label: `${hourLabel(hour)} a ${hourLabel(hour + 1)}`, total: Number(row?.total_cents || 0), tickets: Number(row?.tickets || 0) };
      });
    }
    const list = [];
    for (let date = from; date <= to; date = shift(date, 1)) {
      const row = report.days.find(d => d.date === date);
      list.push({ key: date, short: String(Number(date.slice(8))), label: dayLabel(date, { weekday: 'long', day: 'numeric', month: 'long' }), total: Number(row?.total_cents || 0), tickets: Number(row?.tickets || 0) });
    }
    return list;
  }, [report, singleDay, from, to]);

  const rangeTitle = singleDay
    ? dayLabel(from, { weekday: 'long', day: 'numeric', month: 'long' })
    : `${dayLabel(from, { day: 'numeric', month: 'short' })} al ${dayLabel(to, { day: 'numeric', month: 'short', year: 'numeric' })}`;
  const otherIncome = Number(report?.meal_cents || 0) + Number(report?.extra_cents || 0);

  return <div className="app-page">
    <TopBar title="Ventas" subtitle={locationName || undefined}>
      <button className="icon-btn" onClick={() => void load()} disabled={loading} aria-label="Actualizar ventas"><RefreshCw size={19} className={loading ? 'spin' : ''} /></button>
    </TopBar>
    <OfflineBanner />
    <main className="page-scroll sales">
      <div className="chip-row" role="group" aria-label="Periodo">
        {([['today', 'Hoy'], ['yesterday', 'Ayer'], ['week', '7 días'], ['month', 'Este mes'], ['custom', 'Elegir fechas']] as const).map(([key, label]) =>
          <button key={key} className={`chip ${rangeKey === key ? 'active' : ''}`} aria-pressed={rangeKey === key} onClick={() => { setTurn(null); setTurns([]); setRangeKey(key); }}>{label}</button>)}
      </div>
      {rangeKey === 'custom' && <div className="date-row">
        <label>Desde<input type="date" value={customFrom} max={day} onChange={event => { if (event.target.value) { setTurn(null); setTurns([]); setCustomFrom(event.target.value); } }} /></label>
        <label>Hasta<input type="date" value={customTo} max={day} onChange={event => { if (event.target.value) { setTurn(null); setTurns([]); setCustomTo(event.target.value); } }} /></label>
      </div>}

      {singleDay && turns.length > 0 && <div className="turn-picker" role="group" aria-label="Turno">
        <button aria-pressed={!turn} onClick={() => setTurn(null)}><b>Todo el día</b><small>{plural(turns.length, 'turno', 'turnos')}</small></button>
        {turns.map(item => <button key={item.id} aria-pressed={turnId === item.id} onClick={() => setTurn(item)}><b>{turnName(item)}</b><small>{turnHours(item)}</small><span>{money(item.total_cents)}</span></button>)}
      </div>}
      {error && <div className="notice error" role="alert"><span>{error}</span><button className="ui-btn" onClick={() => void load()}>Reintentar</button></div>}
      {!report && loading && <div className="loading"><div className="spinner" /></div>}

      {report && <div className={loading ? 'is-refreshing' : ''}>
        <section className="receipt" aria-label="Resumen de ventas">
          <p className="receipt-date">{rangeTitle}{turn ? ` · turno ${turnName(turn).toLowerCase()}, ${turnHours(turn)}` : ''}</p>
          <p className="receipt-total">{money(report.gross_cents)}</p>
          <p className="receipt-sub">{report.tickets ? `${plural(report.tickets, 'cuenta cobrada', 'cuentas cobradas')} · promedio ${money(report.gross_cents / report.tickets)}` : 'Todavía no hay cuentas cobradas'}</p>
          <dl>
            <div><dt>Efectivo</dt><dd>{money(report.cash_cents)}</dd></div>
            <div><dt>Transferencia</dt><dd>{money(report.transfer_cents)}</dd></div>
            {report.transfer_banks?.some(row => row.bank) && report.transfer_banks.map(row => <div key={row.bank || 'none'} className="receipt-bank"><dt>{row.bank ? BANKS[row.bank] || row.bank : 'Sin banco'}</dt><dd>{money(row.total_cents)}</dd></div>)}
            {otherIncome > 0 && <div><dt>Otros ingresos anotados en caja</dt><dd>{money(otherIncome)}</dd></div>}
            {report.refund_cents > 0 && <div><dt>{plural(report.refund_count, 'devolución', 'devoluciones')}</dt><dd>−{money(report.refund_cents)}</dd></div>}
            {report.expense_cents > 0 && <div><dt>Gastos de caja</dt><dd>−{money(report.expense_cents)}</dd></div>}
          </dl>
        </section>

        {to === day && !turn?.closed_at && <section className="now-grid" aria-label="En este momento">
          <article><span>Caja</span>{report.open_session
            ? <><b>{money(report.open_session.expected_cash_cents)}</b><small>efectivo que debe haber · abierta {time(report.open_session.opened_at)} por {report.open_session.opened_by}</small></>
            : <><b>Cerrada</b><small>no hay turno abierto</small></>}</article>
          <article><span>Por cobrar</span><b>{money(report.pending.total_cents)}</b><small>{plural(report.pending.count, 'cuenta pendiente', 'cuentas pendientes')}</small></article>
        </section>}

        {bars.length > 1 && <BarChart bars={bars} title={singleDay ? 'Ventas por hora' : 'Ventas por día'} />}

        <div className="segmented" role="tablist">
          {([['tickets', 'Cuentas'], ['products', 'Productos'], ['waiters', 'Meseros'], ['cancelled', 'Anulados']] as const).map(([key, label]) =>
            <button key={key} role="tab" aria-selected={view === key} className={view === key ? 'active' : ''} onClick={() => setView(key)}>{label}</button>)}
        </div>

        {view === 'cancelled' && <section>
          {deliveredCents > 0 && <p className="notice">{money(deliveredCents)} son de pedidos que ya habían salido de cocina. Si el cliente pagó, ese dinero sobra en la caja.</p>}
          {!cancelledRows.length ? <div className="empty">No hay anulados en la lista.</div> : <ol className="rank-list">{cancelledRows.map(cancelledItem)}</ol>}
          {removedRows.length > 0 && <details className="removed-list"><summary>Eliminados ({removedRows.length})</summary><ol className="rank-list">{removedRows.map(cancelledItem)}</ol></details>}
        </section>}

        {view === 'tickets' && <section>
          <label className="search-field"><Search size={18} /><input type="search" value={searchText} onChange={event => setSearchText(event.target.value)} placeholder="Cliente, mesa, mesero o código" aria-label="Buscar cuentas" /></label>
          <div className="chip-row tight" role="group" aria-label="Forma de pago">
            {([['ALL', 'Todas'], ['CASH', 'Efectivo'], ['TRANSFER', 'Transferencia']] as const).map(([key, label]) => <button key={key} className={`chip ${method === key ? 'active' : ''}`} aria-pressed={method === key} onClick={() => setMethod(key)}>{label}</button>)}
          </div>
          {page && (search || method !== 'ALL') && <p className="list-note">{plural(page.total, 'cuenta', 'cuentas')} · {money(page.total_cents)}</p>}
          {page?.rows.length === 0 && <div className="empty">{search || method !== 'ALL' ? 'Ninguna cuenta coincide. Prueba con otra búsqueda.' : 'No hay cuentas cobradas en este periodo.'}</div>}
          <ul className="ticket-list">{page?.rows.map((row, index) => {
            const open = openTicket === row.id;
            const own = turns.find(item => item.id === row.cash_session_id);
            const starts = !turn && own && turns.length > 1 && page.rows[index - 1]?.cash_session_id !== row.cash_session_id;
            return <Fragment key={row.id}>{starts && <li className="turn-mark"><b>{turnName(own)}</b><span>{own.closed_at ? `Cierre de caja ${time(own.closed_at)}` : 'Caja abierta'}</span></li>}<li className={open ? 'open' : ''}>
              <button aria-expanded={open} onClick={() => setOpenTicket(open ? null : row.id)}>
                <span className="ticket-main"><b>{row.customer_name}</b><small>{singleDay ? '' : `${dayLabel(new Intl.DateTimeFormat('en-CA', { timeZone: ZONE }).format(new Date(row.paid_at)), { day: 'numeric', month: 'short' })}, `}{time(row.paid_at)} · {methodName(row.payment_method, row.transfer_bank)}{row.refund_reason !== null ? ' · Devuelta' : ''}</small></span>
                <span className={`ticket-total ${row.refund_reason !== null ? 'refunded' : ''}`}>{money(row.total_cents)}</span>
                <ChevronDown size={18} className="chevron" />
              </button>
              {open && <div className="ticket-detail">
                <ul>{row.items.map((item, index) => <li key={index}><span><b>{item.quantity}</b> {item.name}{item.notes ? <small>{item.notes}</small> : null}</span><span>{money(item.total_cents)}</span></li>)}</ul>
                <p>{row.code}{row.waiter_name && ` · atendió ${row.waiter_name}`}{row.cashier && ` · cobró ${row.cashier}`}</p>
                {row.refund_reason !== null && <p className="refund-note">Devolución: {row.refund_reason || 'sin motivo registrado'}</p>}
              </div>}
            </li></Fragment>;
          })}</ul>
          {page && page.rows.length < page.total && <button className="ui-btn wide" disabled={loadingMore} onClick={() => void loadMore()}>{loadingMore ? 'Cargando…' : `Ver más (faltan ${page.total - page.rows.length})`}</button>}
        </section>}

        {view === 'products' && <RankList empty="Aún no hay productos vendidos en este periodo." rows={report.products.map(p => ({ name: p.name, detail: plural(p.quantity, 'vendido', 'vendidos'), total: p.total_cents }))} />}
        {view === 'waiters' && <RankList empty="Aún no hay pedidos cobrados en este periodo." rows={report.waiters.map(w => ({ name: w.name, detail: plural(w.orders, 'pedido', 'pedidos'), total: w.total_cents }))} />}
        {updatedAt && <p className="updated">Actualizado a las {updatedAt.toLocaleTimeString('es-EC', { hour: '2-digit', minute: '2-digit' })}{to === day ? ' · se actualiza cada 30 segundos' : ''}</p>}
      </div>}
    </main>
    <AdminNav />
  </div>;
}

function RankList({ rows, empty }: { rows: { name: string; detail: string; total: number }[]; empty: string }) {
  if (!rows.length) return <div className="empty">{empty}</div>;
  const max = Math.max(...rows.map(row => row.total), 1);
  return <ol className="rank-list">{rows.map(row => <li key={row.name}>
    <div><b>{row.name}</b><span>{money(row.total)}</span></div>
    <i aria-hidden="true"><u style={{ width: `${Math.max(1, row.total / max * 100)}%` }} /></i>
    <small>{row.detail}</small>
  </li>)}</ol>;
}

function BarChart({ bars, title }: { bars: { key: string; short: string; label: string; total: number; tickets: number }[]; title: string }) {
  const max = Math.max(...bars.map(bar => bar.total), 1);
  const best = bars.reduce((top, bar) => bar.total > top.total ? bar : top, bars[0]);
  const [selected, setSelected] = useState<string | null>(null);
  const active = bars.find(bar => bar.key === selected) || best;
  const step = Math.ceil(bars.length / 10);
  return <section className="chart-card">
    <header><h2>{title}</h2><p aria-live="polite"><b>{money(active.total)}</b> {active.label}{active === best && !selected ? ' (lo más alto)' : ` · ${plural(active.tickets, 'cuenta', 'cuentas')}`}</p></header>
    <div className="bars">{bars.map((bar, index) => <button key={bar.key} className={active.key === bar.key ? 'active' : ''} aria-label={`${bar.label}: ${money(bar.total)}, ${plural(bar.tickets, 'cuenta', 'cuentas')}`}
      onClick={() => setSelected(bar.key)} onMouseEnter={() => setSelected(bar.key)} onMouseLeave={() => setSelected(null)} onFocus={() => setSelected(bar.key)} onBlur={() => setSelected(null)}>
      <span><i style={{ height: bar.total ? `${Math.max(2, bar.total / max * 100)}%` : '0' }} /></span><small>{index % step === 0 ? bar.short : ''}</small></button>)}</div>
  </section>;
}
