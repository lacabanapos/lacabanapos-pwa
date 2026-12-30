import { ReactNode } from 'react';
import { useLocation, useNavigate } from 'react-router-dom';
import { ChartNoAxesColumn, ChefHat, Clock, LogOut, PackageOpen, QrCode, Store, WifiOff } from 'lucide-react';
import { useAuth } from '../lib/auth';
import { useOnline } from '../lib/cloud';
import { confirmAction } from './Feedback';
import { NotificationBell, NotificationInvite } from './Notifications';
import { detachPush } from '../lib/push';

export function TopBar({ title, subtitle, children }: { title: string; subtitle?: ReactNode; children?: ReactNode }) {
  const { logout, ownerInspection, user } = useAuth();
  const navigate = useNavigate();
  const leave = async () => {
    if (!await confirmAction({ title: '¿Cerrar sesión?', message: 'Tendrás que ingresar tu contraseña para volver.', confirmText: 'Cerrar sesión' })) return;
    await Promise.race([detachPush(), new Promise(done => setTimeout(done, 2500))]);
    logout(); navigate('/login');
  };
  return <><header className="topbar">
    <div className="topbar-brand">
      <img className="topbar-mark" src="/logo.png" alt="" width={36} height={36} />
      <div className="topbar-copy"><h1>{title}</h1>{subtitle && <small>{subtitle}</small>}</div>
    </div>
    <div className="topbar-actions">
      {children}
      {['MESERO', 'COCINA', 'ASADOR'].includes(String(user?.role || '').toUpperCase()) && <button className="icon-btn" onClick={() => navigate('/asistencia')} aria-label="Marcar asistencia"><Clock size={19} /></button>}
      <NotificationBell />
      {!ownerInspection && <button className="icon-btn" onClick={() => void leave()} aria-label="Cerrar sesión"><LogOut size={19} /></button>}
    </div>
  </header><NotificationInvite /></>;
}

export function OfflineBanner() {
  const online = useOnline();
  if (online) return null;
  return <div className="offline-banner" role="alert"><WifiOff size={17} /> Sin conexión. Lo que ves puede estar desactualizado.</div>;
}

/** Barra inferior de administración: Ventas, Cocina e Inventario a un toque. */
export function AdminNav() {
  const { isAdmin, ownerInspection, returnToBranches } = useAuth();
  const { pathname } = useLocation();
  const navigate = useNavigate();
  if (!isAdmin) return null;
  const items = [
    { path: '/ventas', label: 'Ventas', icon: ChartNoAxesColumn },
    { path: '/cocina', label: 'Cocina', icon: ChefHat },
    { path: '/inventario', label: 'Inventario', icon: PackageOpen },
    { path: '/menu-qr', label: 'Menú QR', icon: QrCode },
  ];
  return <nav className="admin-nav" aria-label="Secciones">
    {items.map(({ path, label, icon: Icon }) => <button key={path} className={pathname === path ? 'active' : ''} aria-current={pathname === path ? 'page' : undefined} onClick={() => navigate(path)}><Icon size={21} /><span>{label}</span></button>)}
    {ownerInspection && <button onClick={() => { returnToBranches(); navigate('/admin/sucursales'); }}><Store size={21} /><span>Sucursales</span></button>}
  </nav>;
}
