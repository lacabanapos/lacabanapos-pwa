import { createContext, useContext, useEffect, useState, ReactNode } from 'react';
import { User, LocationUser } from '../types';
import { supabase } from './supabase';
import { syncPush } from './push';
import { getOperatorToken, onSessionExpired, OWNER_SESSION_KEY, PWA_TOKEN_KEY, touchSession } from './cloud';

export { getOperatorToken } from './cloud';

interface AuthContextType {
  user: User | null;
  locationId: string | null;
  locationName: string | null;
  locationUsers: LocationUser[];
  ownerInspection: boolean;
  loading: boolean;
  login: (userId: string, password: string) => Promise<void>;
  loginSuperadmin: (email: string, password: string) => Promise<void>;
  enterBranch: (targetLocationId: string) => Promise<void>;
  returnToBranches: () => void;
  logout: () => void;
  sessionNotice: string;
  setLocation: (locationId: string, locationName: string) => Promise<void>;
  isAdmin: boolean;
  isCocina: boolean;
}

const AuthContext = createContext<AuthContextType>({
  user: null,
  locationId: null,
  locationName: null,
  locationUsers: [],
  ownerInspection: false,
  loading: true,
  login: async () => {},
  loginSuperadmin: async () => {},
  enterBranch: async () => {},
  returnToBranches: () => {},
  logout: () => {},
  sessionNotice: '',
  setLocation: async () => {},
  isAdmin: false,
  isCocina: false,
});

export function useAuth() {
  return useContext(AuthContext);
}

export function AuthProvider({ children }: { children: ReactNode }) {
  const [user, setUser] = useState<User | null>(null);
  const [locationId, setLocationId] = useState<string | null>(null);
  const [locationName, setLocationName] = useState<string | null>(null);
  const [locationUsers, setLocationUsers] = useState<LocationUser[]>([]);
  const [ownerInspection, setOwnerInspection] = useState(false);
  const [loading, setLoading] = useState(true);
  const [sessionNotice, setSessionNotice] = useState('');

  useEffect(() => {
    // El QR del POS trae la sucursal: abre directo la lista de personal de ese local.
    const linkedLocation = new URLSearchParams(window.location.search).get('loc');
    const hasSession = localStorage.getItem('pwa_user') && getOperatorToken();
    if (linkedLocation && !hasSession && window.location.pathname !== '/asistencia' && linkedLocation !== localStorage.getItem('pwa_location_id')) {
      localStorage.setItem('pwa_location_id', linkedLocation);
      localStorage.removeItem('pwa_location_name');
    }
    // Restore session from localStorage
    const savedUser = localStorage.getItem('pwa_user');
    const savedLoc = localStorage.getItem('pwa_location_id');
    const savedLocName = localStorage.getItem('pwa_location_name');
    const savedToken = localStorage.getItem(PWA_TOKEN_KEY);

    if (savedUser && savedToken) {
      try {
        const restoredUser = JSON.parse(savedUser) as User;
        if (!savedLoc && restoredUser.role !== 'OWNER') throw new Error('Missing branch context');
        setUser(restoredUser);
        setOwnerInspection(!!localStorage.getItem(OWNER_SESSION_KEY));
        setLocationId(savedLoc || null);
        setLocationName(savedLocName);
        if (savedLoc) void loadLocationUsers(savedLoc);
      } catch {
        localStorage.removeItem('pwa_user');
        localStorage.removeItem('pwa_location_id');
        localStorage.removeItem('pwa_location_name');
      }
    } else if (savedLoc && window.location.pathname !== '/asistencia') {
      // Sin sesión, pero el celular ya sabe en qué sucursal trabaja.
      setLocationId(savedLoc);
      setLocationName(savedLocName);
    }
    setLoading(false);
  }, []);

  async function loadLocationUsers(locId: string) {
    try {
    const { data, error } = await supabase.rpc('get_location_users', {
        p_location_id: locId,
      });
      if (error) throw error;
      setLocationUsers(data || []);
    } catch (err) {
      console.error('Error loading location users:', err);
      // Un corte breve no debe vaciar la lista de personal en la pantalla de ingreso.
    }
  }

  // Mantiene viva la sesión mientras la pantalla está en uso; si venció,
  // avisa y pide la clave en lugar de dejar pedidos viejos congelados.
  useEffect(() => {
    if (!user) return;
    const keepAlive = async () => {
      const ownerToken = JSON.parse(localStorage.getItem(OWNER_SESSION_KEY) || 'null')?.token;
      if (ownerToken) void touchSession(ownerToken);
      await touchSession();
    };
    void keepAlive();
    const timer = window.setInterval(() => void keepAlive(), 20 * 60 * 1000);
    const stop = onSessionExpired(() => {
      const wasOwner = user.role === 'OWNER' || Boolean(localStorage.getItem(OWNER_SESSION_KEY));
      logout(wasOwner);
      setSessionNotice('Tu sesión venció por seguridad. Ingresa de nuevo para continuar.');
    });
    return () => { window.clearInterval(timer); stop(); };
  }, [user]);

  useEffect(() => { if (user) void syncPush(); }, [user?.id, user?.role, locationId]);

  // The selector stays current while the phone is waiting at login. Staff
  // changes made on the desktop therefore do not require clearing browser
  // data or reopening the PWA.
  useEffect(() => {
    if (!locationId || user) return;
    void loadLocationUsers(locationId);
    const timer = window.setInterval(() => void loadLocationUsers(locationId), 15000);
    return () => window.clearInterval(timer);
  }, [locationId, user]);

  async function setLocation(locId: string, locName: string) {
    setLocationId(locId);
    setLocationName(locName);
    localStorage.setItem('pwa_location_id', locId);
    localStorage.setItem('pwa_location_name', locName);
    await loadLocationUsers(locId);
  }

  async function login(userId: string, password: string) {
    if (!locationId) throw new Error('Selecciona una sucursal primero');

    localStorage.removeItem(PWA_TOKEN_KEY);
    const { data, error } = await supabase.rpc('pos_login_session_by_user_id', {
      p_user_id: userId,
      p_password: password,
      p_location_id: locationId,
    });

    if (error) throw error;
    if (!data || data.length === 0) throw new Error('Clave incorrecta.');

    const u = data[0];
    if (!u?.session_token || !u?.user_id) throw new Error('No se pudo crear la sesión cloud. Intenta nuevamente.');
    const newUser: User = {
      id: u.user_id,
      username: u.username || u.display_name,
      display_name: u.display_name,
      role: u.user_role as User['role'],
    };

    setSessionNotice('');
    setUser(newUser);
    setLocationName(u.location_name);
    localStorage.setItem(PWA_TOKEN_KEY, u.session_token);
    localStorage.setItem('pwa_user', JSON.stringify(newUser));
    localStorage.setItem('pwa_location_name', u.location_name);
  }

  async function loginSuperadmin(email: string, password: string) {
    localStorage.removeItem(PWA_TOKEN_KEY);
    localStorage.removeItem(OWNER_SESSION_KEY);
    const { data, error } = await supabase.rpc('pos_superadmin_login', {
      p_login: email.trim().toLowerCase(),
      p_password: password,
    });
    if (error) throw error;
    const session = Array.isArray(data) ? data[0] : data;
    if (!session?.session_token || !session?.user_id) {
      throw new Error('Usuario o contraseña incorrectos.');
    }

    const owner: User = {
      id: session.user_id,
      username: session.username || email.trim().toLowerCase(),
      display_name: session.display_name || 'Propietario',
      role: 'OWNER',
    };
    setSessionNotice('');
    setUser(owner);
    setOwnerInspection(false);
    setLocationId(session.location_id || null);
    setLocationName(session.business_name || 'Administración del negocio');
    localStorage.setItem(PWA_TOKEN_KEY, session.session_token);
    localStorage.setItem('pwa_user', JSON.stringify(owner));
    if (session.location_id) localStorage.setItem('pwa_location_id', session.location_id);
    else localStorage.removeItem('pwa_location_id');
    localStorage.setItem('pwa_location_name', session.business_name || 'Administración del negocio');
  }

  async function enterBranch(targetLocationId: string) {
    if (user?.role !== 'OWNER') throw new Error('Inicia sesión como propietario para abrir una sucursal.');
    const { data, error } = await supabase.rpc('pos_owner_enter_location_global', {
      p_token: getOperatorToken(), p_target_location_id: targetLocationId,
    });
    if (error) throw error;
    const session = Array.isArray(data) ? data[0] : data;
    if (!session?.session_token || !session?.location_id) throw new Error('No se pudo abrir la sucursal.');

    localStorage.setItem(OWNER_SESSION_KEY, JSON.stringify({
      user, locationId, locationName, token: getOperatorToken(),
    }));
    const branchUser: User = { ...user, role: 'ADMIN' };
    setUser(branchUser);
    setOwnerInspection(true);
    localStorage.setItem('pwa_user', JSON.stringify(branchUser));

    setLocationId(session.location_id);
    setLocationName(session.location_name);
    localStorage.setItem(PWA_TOKEN_KEY, session.session_token);
    localStorage.setItem('pwa_location_id', session.location_id);
    localStorage.setItem('pwa_location_name', session.location_name);
  }

  function returnToBranches() {
    try {
      const saved = JSON.parse(localStorage.getItem(OWNER_SESSION_KEY) || 'null');
      if (!saved?.user || !saved?.token) throw new Error('No existe una sesión de propietario para restaurar.');
      setUser(saved.user);
      setOwnerInspection(false);
      setLocationId(saved.locationId || null);
      setLocationName(saved.locationName || 'Administración del negocio');
      localStorage.setItem('pwa_user', JSON.stringify(saved.user));
      if (saved.locationId) localStorage.setItem('pwa_location_id', saved.locationId);
      else localStorage.removeItem('pwa_location_id');
      localStorage.setItem('pwa_location_name', saved.locationName || 'Administración del negocio');
      localStorage.setItem(PWA_TOKEN_KEY, saved.token);
      localStorage.removeItem(OWNER_SESSION_KEY);
    } catch (error) {
      console.error('Could not restore owner session:', error);
      logout();
      window.location.assign('/login');
    }
  }

  function logout(forgetLocation: unknown = false) {
    const leavingBusiness = forgetLocation === true || user?.role === 'OWNER' || ownerInspection;
    setUser(null);
    setOwnerInspection(false);
    localStorage.removeItem('pwa_user');
    // El celular del personal conserva su sucursal para no elegirla cada turno.
    if (leavingBusiness) {
      setLocationId(null);
      setLocationName(null);
      setLocationUsers([]);
      localStorage.removeItem('pwa_location_id');
      localStorage.removeItem('pwa_location_name');
    }
    localStorage.removeItem(PWA_TOKEN_KEY);
    localStorage.removeItem(OWNER_SESSION_KEY);
    void supabase.auth.signOut();
  }

  const isAdmin = user?.role === 'ADMIN' || user?.role === 'OWNER';
  const isCocina = user?.role === 'COCINA' || user?.role === 'ASADOR';

  return (
    <AuthContext.Provider value={{
      user, locationId, locationName, locationUsers, ownerInspection,
      loading, login, loginSuperadmin, enterBranch, returnToBranches, logout, sessionNotice, setLocation, isAdmin, isCocina,
    }}>
      {children}
    </AuthContext.Provider>
  );
}

