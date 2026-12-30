import { useState, useEffect, FormEvent } from 'react';
import { useAuth } from '../lib/auth';
import { useNavigate } from 'react-router-dom';
import { supabase } from '../lib/supabase';
import { Location } from '../types';
import { ChevronRight, Clock, KeyRound, Store } from 'lucide-react';

export default function Login() {
  const { user, locationId, locationName, locationUsers, login, loginSuperadmin, setLocation, sessionNotice } = useAuth();
  const navigate = useNavigate();

  const [step, setStep] = useState<'location' | 'user'>(locationId ? 'user' : 'location');
  const [locations, setLocations] = useState<Location[]>([]);
  const [selectedUserId, setSelectedUserId] = useState<string | null>(null);
  const [password, setPassword] = useState('');
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(false);
  const [loadingLocations, setLoadingLocations] = useState(true);
  const [locationsError, setLocationsError] = useState('');
  const [ownerLogin, setOwnerLogin] = useState(false);
  const [ownerEmail, setOwnerEmail] = useState('');
  const [ownerPassword, setOwnerPassword] = useState('');
  const notice = sessionNotice ? <div className="notice" role="status"><span>{sessionNotice}</span></div> : null;

  // La sucursal guardada (o la del QR) se conoce un instante después de abrir.
  useEffect(() => { if (locationId) setStep('user'); }, [locationId]);

  useEffect(() => {
    if (user) {
      navigate(user.role === 'OWNER' && !locationId ? '/admin/sucursales' : '/');
      return;
    }
    loadLocations();
  }, [user, locationId]);

  async function loadLocations() {
    setLoadingLocations(true);
    setLocationsError('');
    try {
      const { data, error } = await supabase
        .from('locations')
        .select('id,name,business_id,active,created_at')
        .eq('active', true)
        .order('name');
      if (error) throw error;
      setLocations(data || []);
      if (locationId) {
        const linked = (data || []).find((item) => item.id === locationId);
        // El dueño pudo ocultar el local que este celular tenía guardado.
        if (!linked) setStep('location');
        else if (!locationName) void setLocation(linked.id, linked.name);
      }
    } catch (err) {
      console.error('Error loading locations:', err);
      setLocationsError('No se pudo consultar la lista de sucursales. Revisa tu conexión y vuelve a intentar.');
    } finally {
      setLoadingLocations(false);
    }
  }

  function selectLocation(loc: Location) {
    setLocation(loc.id, loc.name);
    setStep('user');
    if (navigator.vibrate) navigator.vibrate(30);
  }

  async function handleLogin(e: FormEvent) {
    e.preventDefault();
    const selectedUser = locationUsers.find((u) => u.user_id === selectedUserId);
    if (!selectedUser) {
      setError('Selecciona tu usuario');
      return;
    }
    if (!password.trim()) {
      setError('Ingresa tu contraseña');
      return;
    }

    setLoading(true);
    setError('');
    try {
      await login(selectedUser.user_id, password);
      if (navigator.vibrate) navigator.vibrate([50, 30, 50]);
      navigate('/');
    } catch (err: any) {
      setError(err?.message || 'Credenciales incorrectas');
    } finally {
      setLoading(false);
    }
  }

  async function handleOwnerLogin(e: FormEvent) {
    e.preventDefault();
    setLoading(true);
    setError('');
    try {
      await loginSuperadmin(ownerEmail, ownerPassword);
      navigate('/admin/sucursales');
    } catch (err: any) {
      setError(err?.message || 'No se pudo validar el acceso de propietario.');
    } finally {
      setLoading(false);
    }
  }

  if (step === 'location') {
    return (
      <div className="login-screen">
        <main className="login-panel">
          <img className="login-mark" src="/logo.png" alt="La Cabaña POS" width={112} height={112} />
          {!ownerLogin ? <>
            <h1>¿En qué local trabajas hoy?</h1>
            {notice}
            {loadingLocations ? <div className="loading"><div className="spinner" /></div>
              : locationsError ? <div className="notice error" role="alert"><span>{locationsError}</span><button className="ui-btn" onClick={() => void loadLocations()}>Reintentar</button></div>
              : locations.length === 0 ? <div className="empty">Todavía no hay locales. El dueño los crea desde “Entrar como dueño”.</div>
              : <div className="choice-list">{locations.map((loc) => <button key={loc.id} onClick={() => selectLocation(loc)}><Store size={20} /><span>{loc.name}</span><ChevronRight size={20} /></button>)}</div>}
            <button className="choice-owner" onClick={() => { setOwnerLogin(true); setError(''); }}><KeyRound size={18} /> Entrar como dueño</button>
          </> : <form className="login-form" onSubmit={handleOwnerLogin}>
            <h1>Entrar como dueño</h1>
            <p>Revisa las ventas y administra todos tus locales.</p>
            {notice}
            <label>Usuario o correo<input className="login-input" type="text" autoCapitalize="none" autoCorrect="off" autoComplete="username" value={ownerEmail} onChange={e => setOwnerEmail(e.target.value)} required autoFocus /></label>
            <label>Contraseña<input className="login-input" type="password" autoComplete="current-password" value={ownerPassword} onChange={e => setOwnerPassword(e.target.value)} required /></label>
            {error && <div className="login-err" role="alert">{error}</div>}
            <button className="ui-btn primary wide" type="submit" disabled={loading}>{loading ? 'Entrando…' : 'Entrar'}</button>
            <button className="ui-btn ghost wide" type="button" onClick={() => { setOwnerLogin(false); setOwnerPassword(''); setError(''); }}>Volver a los locales</button>
          </form>}
        </main>
      </div>
    );
  }

  const selectedUser = locationUsers.find((u) => u.user_id === selectedUserId);
  return (
    <div className="login-screen">
      <main className="login-panel">
        <img className="login-mark small" src="/logo.png" alt="La Cabaña POS" width={72} height={72} />
        {!selectedUser ? <>
          <h1>¿Quién eres?</h1>
          <p>{locationName || 'La Cabaña'}</p>
          {notice}
          {locationUsers.length === 0 ? <div className="loading"><div className="spinner" /></div> : <div className="user-grid">
            {locationUsers.map((u) => <button key={u.user_id} onClick={() => { setSelectedUserId(u.user_id); setPassword(''); setError(''); }}>
              <span className="avatar-circle" aria-hidden="true">{u.display_name?.charAt(0).toUpperCase() || '?'}</span><span>{u.display_name}</span>
            </button>)}
          </div>}
          <button className="choice-owner" onClick={() => navigate('/asistencia')}><Clock size={18} /> Solo marcar mi asistencia</button>
          <button className="ui-btn ghost wide" onClick={() => { setStep('location'); setSelectedUserId(null); setPassword(''); }}>Cambiar de local</button>
        </> : <form className="login-form" onSubmit={handleLogin}>
          <span className="avatar-circle large" aria-hidden="true">{selectedUser.display_name?.charAt(0).toUpperCase()}</span>
          <h1>{selectedUser.display_name}</h1>
          <label>Contraseña<input key={selectedUser.user_id} className="login-input" type="password" autoComplete="current-password" autoFocus value={password} onChange={(e) => { setPassword(e.target.value); setError(''); }} /></label>
          {error && <div className="login-err" role="alert">{error}</div>}
          <button className="ui-btn primary wide" type="submit" disabled={loading || !password}>{loading ? 'Entrando…' : 'Entrar'}</button>
          <button className="ui-btn ghost wide" type="button" onClick={() => { setSelectedUserId(null); setPassword(''); setError(''); }}>No soy yo</button>
        </form>}
      </main>
    </div>
  );
}
