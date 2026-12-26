import { useState } from 'react';
import { Bell, BellOff, BellRing, X } from 'lucide-react';
import { useAuth } from '../lib/auth';
import { disablePush, enablePush, testPush, usePushState } from '../lib/push';
import { notify } from './Feedback';

const LATER_KEY = 'pwa_push_later';
const reasons = (role: string) => role === 'MESERO' ? 'Te avisa cuando tu pedido esté listo, aunque tengas la app cerrada.'
  : role === 'COCINA' ? 'Te avisa de pedidos nuevos, cambiados o anulados, aunque tengas la app cerrada.'
  : role === 'ASADOR' ? 'Te avisa cuando un pedido lleve asado, cambie o se anule.'
  : 'Te avisa cuando cierren la caja, con lo que sobró o faltó, y cuando anulen un pedido que ya había salido de cocina.';

async function activate() {
  try { if (await enablePush()) notify('Notificaciones activadas en este celular.'); else notify('No se dio el permiso.', 'error'); }
  catch (error: any) { notify(error?.message || 'No se pudieron activar.', 'error'); }
}

export function NotificationBell({ className = 'icon-btn' }: { className?: string }) {
  const { user } = useAuth();
  const state = usePushState();
  const [open, setOpen] = useState(false);
  const [busy, setBusy] = useState(false);
  if (!user || state === 'none' || state === 'loading') return null;
  const run = async (action: () => Promise<void>) => { setBusy(true); try { await action(); } finally { setBusy(false); } };
  return <>
    <button className={`${className} ${state === 'on' ? '' : 'bell-off'}`} onClick={() => setOpen(true)} aria-label={state === 'on' ? 'Notificaciones activadas' : 'Activar notificaciones'}>{state === 'on' ? <Bell size={19} /> : <BellOff size={19} />}</button>
    {open && <div className="overlay open" onClick={event => { if (event.target === event.currentTarget) setOpen(false); }}><div className="sheet" role="dialog" aria-modal="true" aria-label="Notificaciones">
      <div className="sheet-head"><h2>Notificaciones</h2><button className="icon-btn" onClick={() => setOpen(false)} aria-label="Cerrar"><X size={20} /></button></div>
      <div className="sheet-body push-body">
        <p>{reasons(user.role)}</p>
        {state === 'install' && <ol><li>En Safari, toca el botón Compartir.</li><li>Elige “Agregar a inicio”.</li><li>Abre La Cabaña desde ese ícono, entra y toca esta campana.</li></ol>}
        {state === 'blocked' && <p>Este celular las tiene bloqueadas. Abre los ajustes del celular, busca La Cabaña o tu navegador, permite las notificaciones y vuelve a entrar.</p>}
        {state === 'off' && <button className="ui-btn primary" disabled={busy} onClick={() => void run(async () => { await activate(); setOpen(false); })}><BellRing size={18} /> {busy ? 'Activando…' : 'Activar en este celular'}</button>}
        {state === 'on' && <>
          <button className="ui-btn primary" disabled={busy} onClick={() => void run(async () => { try { await testPush(); notify('Enviada. Debe llegarte en unos segundos.'); } catch (error: any) { notify(error?.message || 'No se pudo enviar.', 'error'); } })}><BellRing size={18} /> Enviar una de prueba</button>
          <button className="ui-btn" disabled={busy} onClick={() => void run(async () => { await disablePush(); setOpen(false); notify('Notificaciones apagadas en este celular.'); })}>Apagar en este celular</button>
        </>}
      </div>
    </div></div>}
  </>;
}

/** Invitación única; si la cierran, queda la campana. */
export function NotificationInvite() {
  const { user } = useAuth();
  const state = usePushState();
  const [hidden, setHidden] = useState(() => { try { return localStorage.getItem(LATER_KEY) === '1'; } catch { return false; } });
  if (!user || hidden || state !== 'off') return null;
  const later = () => { try { localStorage.setItem(LATER_KEY, '1'); } catch { /* sin almacenamiento */ } setHidden(true); };
  return <div className="push-invite" role="note"><BellRing size={20} aria-hidden="true" /><span><b>Activa las notificaciones.</b> {reasons(user.role)}</span><div><button className="ui-btn" onClick={later}>Ahora no</button><button className="ui-btn primary" onClick={() => { later(); void activate(); }}>Activar</button></div></div>;
}
