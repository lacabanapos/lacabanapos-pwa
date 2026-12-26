import { useEffect, useMemo, useState } from 'react';
import QRCode from 'qrcode';
import { Download, ExternalLink, Eye, EyeOff, Pencil, Search, X } from 'lucide-react';
import { useAuth } from '../lib/auth';
import { callCloud, getOperatorToken } from '../lib/cloud';
import { notify } from '../components/Feedback';
import { AdminNav, OfflineBanner, TopBar } from '../components/Shell';

type Row = { id: string; name: string; price_cents: number; visible: boolean; menu_name: string | null; menu_note: string | null; category: string };
const money = (cents: number) => `$${(cents / 100).toFixed(2)}`;
const SITE = 'https://lacabanapos-pwa.vercel.app';

/** Cartel listo para imprimir: el QR y una línea que dice qué hacer. */
async function poster(url: string, business: string) {
  const canvas = document.createElement('canvas'); canvas.width = 1200; canvas.height = 1600;
  const ctx = canvas.getContext('2d')!;
  await document.fonts.load('700 90px "Outfit Variable"');
  ctx.fillStyle = '#fff'; ctx.fillRect(0, 0, 1200, 1600);
  ctx.fillStyle = '#161618'; ctx.fillRect(0, 0, 1200, 330);
  ctx.textAlign = 'center'; ctx.fillStyle = '#e6c65c'; ctx.font = '700 120px "Outfit Variable", sans-serif'; ctx.fillText(business, 600, 205, 1080);
  const qr = document.createElement('canvas');
  await QRCode.toCanvas(qr, url, { width: 860, margin: 2, errorCorrectionLevel: 'M', color: { dark: '#000000', light: '#ffffff' } });
  ctx.drawImage(qr, 170, 385, 860, 860);
  ctx.fillStyle = '#161618'; ctx.font = '700 88px "Outfit Variable", sans-serif'; ctx.fillText('Mira el menú aquí', 600, 1380, 1080);
  ctx.font = '400 50px "Outfit Variable", sans-serif'; ctx.fillStyle = '#44423d'; ctx.fillText('Apunta con la cámara de tu celular', 600, 1470, 1080);
  return canvas.toDataURL('image/png');
}

export default function MenuQr() {
  const { locationId, locationName } = useAuth();
  const [rows, setRows] = useState<Row[]>([]);
  const [slug, setSlug] = useState<string | null>(null);
  const [status, setStatus] = useState<'loading' | 'ready' | string>('loading');
  const [image, setImage] = useState('');
  const [query, setQuery] = useState('');
  const [editing, setEditing] = useState<Row | null>(null);
  const [saving, setSaving] = useState<string | null>(null);
  const url = slug ? `${SITE}/menu/${slug}` : '';

  const load = async () => {
    try { const data = await callCloud<{ slug: string | null; products: Row[] }>('pos_menu_admin_list', { p_token: getOperatorToken(), p_location_id: locationId }); setRows(data.products); setSlug(data.slug); setStatus('ready'); }
    catch (error: any) { setStatus(error?.message || 'No se pudo cargar el menú.'); }
  };
  useEffect(() => { void load(); }, [locationId]);
  useEffect(() => { if (url) void poster(url, 'La Cabaña').then(setImage).catch(() => setImage('')); }, [url]);
  const save = async (row: Row) => {
    setSaving(row.id);
    try { await callCloud('pos_menu_admin_save', { p_token: getOperatorToken(), p_location_id: locationId, p_product_id: row.id, p_visible: row.visible, p_name: row.menu_name || '', p_note: row.menu_note || '' }); setRows(current => current.map(item => item.id === row.id ? { ...row, menu_name: row.menu_name?.trim() || null, menu_note: row.menu_note?.trim() || null } : item)); return true; }
    catch (error: any) { notify(error?.message || 'No se pudo guardar.', 'error'); return false; }
    finally { setSaving(null); }
  };
  const groups = useMemo(() => {
    const text = query.trim().toLowerCase(); const map = new Map<string, Row[]>();
    for (const row of rows) if (!text || `${row.name} ${row.menu_name || ''}`.toLowerCase().includes(text)) map.set(row.category, [...(map.get(row.category) || []), row]);
    return [...map];
  }, [rows, query]);

  return <div className="app-page">
    <TopBar title="Menú QR" subtitle={locationName || undefined} />
    <OfflineBanner />
    <main className="page-scroll menu-admin">
      {status === 'loading' ? <div className="loading"><div className="spinner" /></div> : status !== 'ready' ? <div className="notice error" role="alert">{status}</div> : <>
        {url ? <section className="qr-card">
          {image && <img src={image} alt="Cartel con el código QR del menú" width={180} height={240} />}
          <div><h2>El cliente lo escanea y ve el menú</h2><p>Los precios salen del sistema. Si cambias uno, el código impreso sigue sirviendo.</p>
            <a className="ui-btn primary" href={image || undefined} download="Menu-QR-La-Cabana.png"><Download size={18} /> Descargar para imprimir</a>
            <a className="ui-btn" href={url} target="_blank" rel="noreferrer"><ExternalLink size={18} /> Ver el menú</a></div>
        </section> : <div className="empty">Este local todavía no tiene menú público.</div>}
        <label className="search-field"><Search size={18} /><input type="search" placeholder="Buscar producto" aria-label="Buscar producto" value={query} onChange={event => setQuery(event.target.value)} /></label>
        {groups.map(([category, list]) => <section key={category}><h2>{category} <small>{list.filter(row => row.visible).length} de {list.length} en el menú</small></h2>
          <ul className="menu-rows">{list.map(row => <li key={row.id} className={row.visible ? '' : 'off'}>
            <div><b>{row.menu_name || row.name}</b><small>{money(row.price_cents)}{row.menu_name && row.menu_name !== row.name ? ` · en el sistema: ${row.name}` : ''}{row.visible ? '' : ' · no sale en el menú'}</small>{row.menu_note && <small>{row.menu_note}</small>}</div>
            <button className="icon-btn" onClick={() => setEditing(row)} aria-label={`Cambiar el nombre de ${row.menu_name || row.name}`}><Pencil size={18} /></button>
            <button className="icon-btn" disabled={saving === row.id} aria-pressed={row.visible} onClick={() => void save({ ...row, visible: !row.visible })} aria-label={row.visible ? `Quitar del menú ${row.menu_name || row.name}` : `Poner en el menú ${row.menu_name || row.name}`}>{row.visible ? <Eye size={19} /> : <EyeOff size={19} />}</button>
          </li>)}</ul></section>)}
      </>}
    </main>
    <AdminNav />
    {editing && <div className="overlay open" onClick={event => { if (event.target === event.currentTarget) setEditing(null); }}><form className="sheet" role="dialog" aria-modal="true" aria-label="Cambiar cómo sale en el menú" onSubmit={async event => { event.preventDefault(); if (await save(editing)) { setEditing(null); notify('Guardado. El menú ya cambió.'); } }}>
      <div className="sheet-head"><h2>Cómo sale en el menú</h2><button type="button" className="icon-btn" onClick={() => setEditing(null)} aria-label="Cerrar"><X size={20} /></button></div>
      <div className="sheet-body menu-form"><p>En el sistema se llama “{editing.name}”. Eso no cambia.</p>
        <label>Nombre para el cliente<input maxLength={90} value={editing.menu_name || ''} placeholder={editing.name} onChange={event => setEditing({ ...editing, menu_name: event.target.value })} /></label>
        <label>Descripción (opcional)<input maxLength={160} value={editing.menu_note || ''} placeholder="Ej.: con arroz, menestra y ensalada" onChange={event => setEditing({ ...editing, menu_note: event.target.value })} /></label></div>
      <div className="sheet-footer"><div className="sheet-buttons"><button type="button" className="ui-btn" onClick={() => setEditing(null)}>Cancelar</button><button className="ui-btn success" disabled={saving === editing.id}>Guardar</button></div></div>
    </form></div>}
  </div>;
}
