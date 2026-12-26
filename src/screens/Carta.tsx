import { useEffect, useMemo, useRef, useState } from 'react';
import { useParams } from 'react-router-dom';
import { supabase } from '../lib/supabase';

type Item = { name: string; note: string | null; price_cents: number };
type Menu = { business: string; location: string; categories: { name: string; items: Item[] }[] };
const price = (cents: number) => `$${(cents / 100).toFixed(2)}`;
const FAMILIES: [RegExp, string][] = [[/^bol[oó]n/i, 'Bolones'], [/^tortilla/i, 'Tortillas'], [/^patac/i, 'Patacones'], [/^tonga/i, 'Tongas'], [/^seco/i, 'Secos'], [/^porci/i, 'Porciones']];
/** Una categoría larga se lee mejor por familias: Bolones, Tortillas… */
function families(items: Item[]) {
  if (items.length < 12) return [{ title: '', items }];
  const groups = new Map<string, Item[]>();
  for (const item of items) { const title = FAMILIES.find(([rule]) => rule.test(item.name))?.[1] || ''; groups.set(title, [...(groups.get(title) || []), item]); }
  const small = [...groups].filter(([title, list]) => title && list.length < 3);
  for (const [title, list] of small) { groups.delete(title); groups.set('', [...(groups.get('') || []), ...list]); }
  if (groups.size < 2) return [{ title: '', items }];
  return [...groups].sort(([a], [b]) => Number(!a) - Number(!b)).map(([title, list]) => ({ title: title || 'Más opciones', items: [...list].sort((a, b) => a.price_cents - b.price_cents) }));
}

export default function Carta() {
  const { slug } = useParams();
  const [menu, setMenu] = useState<Menu | null>(null);
  const [status, setStatus] = useState<'loading' | 'ready' | 'missing' | 'error'>('loading');
  const [active, setActive] = useState(0);
  const scroller = useRef<HTMLDivElement>(null);
  const load = async () => {
    setStatus('loading');
    const { data, error } = await supabase.rpc('pos_public_menu', { p_slug: slug });
    if (error) { setStatus('error'); return; }
    if (!data) { setStatus('missing'); return; }
    setMenu(data as Menu); setStatus('ready');
    document.title = `Menú de ${(data as Menu).business}`;
  };
  useEffect(() => { void load(); }, [slug]);
  const sections = useMemo(() => (menu?.categories || []).map(category => ({ ...category, groups: families(category.items) })), [menu]);

  const onScroll = () => {
    const box = scroller.current; if (!box) return;
    const top = box.getBoundingClientRect().top + 90;
    const list = [...box.querySelectorAll('section')];
    let index = 0; list.forEach((section, i) => { if (section.getBoundingClientRect().top <= top) index = i; });
    if (box.scrollTop + box.clientHeight >= box.scrollHeight - 4) index = list.length - 1;
    setActive(index);
  };
  // Solo se mueve la fila de categorías: scrollIntoView cortaría el desplazamiento de la página.
  useEffect(() => { const tab = document.getElementById(`tab-${active}`), row = tab?.parentElement; if (tab && row) row.scrollLeft = tab.offsetLeft - (row.clientWidth - tab.offsetWidth) / 2; }, [active]);
  const go = (index: number) => document.getElementById(`cat-${index}`)?.scrollIntoView({ behavior: window.matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });

  if (status !== 'ready' || !menu) return <div className="carta carta-state">{status === 'loading' ? <div className="spinner" /> : <><h1>{status === 'missing' ? 'Este menú no está disponible' : 'No se pudo abrir el menú'}</h1><p>{status === 'missing' ? 'Pídele el menú a tu mesero.' : 'Revisa tu internet y vuelve a intentar.'}</p>{status === 'error' && <button className="ui-btn primary" onClick={() => void load()}>Intentar de nuevo</button>}</>}</div>;
  return <div className="carta" ref={scroller} onScroll={onScroll}>
    <header className="carta-head"><img src="/logo.png" alt="" width={64} height={64} /><h1>{menu.business}</h1><p>{menu.location.toLowerCase().replace(/(^|\s)\S/g, letter => letter.toUpperCase())}</p></header>
    <nav className="carta-tabs" aria-label="Categorías">{sections.map((section, i) => <button key={section.name} id={`tab-${i}`} className={active === i ? 'active' : ''} aria-current={active === i ? 'true' : undefined} onClick={() => go(i)}>{section.name}</button>)}</nav>
    <main>{sections.map((section, i) => <section key={section.name} id={`cat-${i}`}><h2>{section.name}</h2>
      {section.groups.map(group => <div key={group.title}>{group.title && <h3>{group.title}</h3>}<ul>{group.items.map((item, k) => <li key={k}><div><span>{item.name}</span>{item.note && <small>{item.note}</small>}</div><b>{price(item.price_cents)}</b></li>)}</ul></div>)}
    </section>)}</main>
    <footer>Pregunta a tu mesero qué hay disponible hoy.</footer>
  </div>;
}
