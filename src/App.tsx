import { BrowserRouter, Routes, Route, Navigate } from 'react-router-dom';
import { AuthProvider, useAuth } from './lib/auth';
import Login from './screens/Login';
import Kitchen from './screens/Kitchen';
import Waiter from './screens/Waiter';
import Attendance from './screens/Attendance';
import BranchAdmin from './screens/BranchAdmin';
import Inventory from './screens/Inventory';
import Sales from './screens/Sales';
import { FeedbackHost } from './components/Feedback';
import { lazy, ReactNode, Suspense } from 'react';

const Carta = lazy(() => import('./screens/Carta'));
const MenuQr = lazy(() => import('./screens/MenuQr'));
const waiting = <div className="loading"><div className="spinner" /></div>;

function ProtectedRoute({ children, roles }: { children: ReactNode; roles?: string[] }) {
  const { user, loading } = useAuth();
  if (loading) return <div className="loading"><div className="spinner" /></div>;
  if (!user) return <Navigate to="/login" replace />;
  if (roles && !roles.includes(user.role)) return <Navigate to="/" replace />;
  return <>{children}</>;
}

function RoleRedirect() {
  const { user, loading } = useAuth();
  if (loading) return <div className="loading"><div className="spinner" /></div>;
  if (!user) return <Navigate to="/login" replace />;
  const role = (user.role || '').toUpperCase();
  if (role === 'OWNER') return <Navigate to="/admin/sucursales" replace />;
  if (role === 'ADMIN') return <Navigate to="/ventas" replace />;
  if (role === 'COCINA' || role === 'ASADOR') return <Navigate to="/cocina" replace />;
  return <Navigate to="/mesero" replace />;
}

export default function App() {
  return (
    <BrowserRouter>
      <AuthProvider>
        <Routes>
          <Route path="/login" element={<Login />} />
          <Route path="/ventas" element={<ProtectedRoute roles={['ADMIN']}><Sales /></ProtectedRoute>} />
          <Route path="/cocina" element={<ProtectedRoute roles={['ADMIN', 'COCINA', 'ASADOR']}><Kitchen /></ProtectedRoute>} />
          <Route path="/mesero" element={<ProtectedRoute><Waiter /></ProtectedRoute>} />
          <Route path="/menu/:slug" element={<Suspense fallback={waiting}><Carta /></Suspense>} />
          <Route path="/menu-qr" element={<ProtectedRoute roles={['ADMIN']}><Suspense fallback={waiting}><MenuQr /></Suspense></ProtectedRoute>} />
          <Route path="/asistencia" element={<Attendance />} />
          <Route path="/admin/sucursales" element={<ProtectedRoute roles={['OWNER']}><BranchAdmin /></ProtectedRoute>} />
          <Route path="/inventario" element={<ProtectedRoute roles={['ADMIN', 'OWNER']}><Inventory /></ProtectedRoute>} />
          <Route path="/" element={<RoleRedirect />} />
          <Route path="*" element={<Navigate to="/" replace />} />
        </Routes>
        <FeedbackHost />
      </AuthProvider>
    </BrowserRouter>
  );
}

