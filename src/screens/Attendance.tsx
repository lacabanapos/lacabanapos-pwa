import { FormEvent, useEffect, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { CircleCheck, MapPin } from 'lucide-react';
import { supabase } from '../lib/supabase';
import { useAuth } from '../lib/auth';
import { getOperatorToken } from '../lib/cloud';

type Person = { id: string; name: string; token: string };
type Place = { lat: number; lng: number; accuracy: number };
const LAST_USER = 'attendance_last_user';
const PENDING = 'attendance_pending_event_id';
const read = (key: string) => { try { return localStorage.getItem(key) || ''; } catch { return ''; } };
const write = (key: string, value: string) => { try { if (value) localStorage.setItem(key, value); else localStorage.removeItem(key); } catch { /* sin almacenamiento */ } };
const newId = () => crypto.randomUUID ? crypto.randomUUID() : `${Date.now()}-${Math.random()}`;

function deviceId() {
  const saved = read('attendance_device_id');
  if (saved) return saved;
  const id = newId(); write('attendance_device_id', id); return id;
}

/** Espera la mejor ubicación: la primera que da el celular suele fallar por cientos de metros. */
function findPlace(): Promise<Place> {
  return new Promise((resolve, reject) => {
    if (!navigator.geolocation) { reject(new Error('Este celular no permite usar la ubicación.')); return; }
    let best: Place | null = null;
    let watch = 0;
    const finish = (error?: Error) => { navigator.geolocation.clearWatch(watch); window.clearTimeout(timer); if (best) resolve(best); else reject(error || new Error('No se encontró tu ubicación. Acércate a la puerta y vuelve a intentar.')); };
    const timer = window.setTimeout(() => finish(), 15000);
    watch = navigator.geolocation.watchPosition(
      ({ coords }) => { if (!best || coords.accuracy < best.accuracy) best = { lat: coords.latitude, lng: coords.longitude, accuracy: coords.accuracy }; if (best.accuracy <= 40) finish(); },
      error => { if (error.code === error.PERMISSION_DENIED) finish(new Error('Permite el uso de la ubicación para marcar. Se activa en los ajustes del celular.')); },
      { enableHighAccuracy: true, timeout: 14000, maximumAge: 0 },
    );
  });
}

export default function Attendance() {
  const [params] = useSearchParams();
  const { user, loading: authLoading, locationId: savedLocation, locationUsers } = useAuth();
  const locationId = params.get('loc') || savedLocation;
  const code = params.get('code') || '';
  const [person, setPerson] = useState<Person | null>(null);
  const [other, setOther] = useState(false);
  const [username, setUsername] = useState(read(LAST_USER));
  const [password, setPassword] = useState('');
  const [nextType, setNextType] = useState<'ENTRY' | 'EXIT' | null>(null);
  const [busy, setBusy] = useState('');
  const [error, setError] = useState('');
  const [done, setDone] = useState<{ type: string; at: string } | null>(null);
  const people = locationId === savedLocation ? locationUsers : [];

  const start = async (next: Person) => {
    const { data, error: failure } = await supabase.rpc('pos_get_last_attendance', { p_token: next.token, p_location_id: locationId, p_user_id: next.id });
    if (failure) throw failure;
    setNextType(data === 'ENTRY' ? 'EXIT' : 'ENTRY'); setPerson(next); setError('');
  };
  // Quien ya entró a la app marca sin volver a escribir su clave.
  useEffect(() => {
    const token = getOperatorToken();
    if (authLoading || other || person || !user || !token || !locationId || locationId !== savedLocation) return;
    start({ id: user.id, name: user.display_name || user.username, token }).catch(() => setOther(true));
  }, [authLoading, user, locationId, savedLocation, other]);

  const login = async (event: FormEvent) => {
    event.preventDefault();
    if (!username.trim() || !password || (people.length && !people.some(item => item.user_id === username))) { setError('Elige tu usuario y escribe tu contraseña.'); return; }
    setBusy('Entrando…'); setError('');
    try {
      const { data, error: failure } = await people.length
        ? await supabase.rpc('pos_login_session_by_user_id', { p_user_id: username, p_password: password, p_location_id: locationId })
        : await supabase.rpc('pos_login_session', { p_username: username.trim().toLowerCase(), p_password: password, p_location_id: locationId });
      if (failure) throw failure;
      const row = Array.isArray(data) ? data[0] : data;
      if (!row?.session_token || !row?.user_id) throw new Error('Usuario o contraseña incorrectos.');
      await start({ id: row.user_id, name: row.display_name || row.username, token: row.session_token });
      write(LAST_USER, row.user_id); setPassword('');
    } catch (cause: any) { setError(cause?.message || 'Usuario o contraseña incorrectos.'); }
    finally { setBusy(''); }
  };

  const mark = async () => {
    if (!person || !nextType) return;
    setBusy('Buscando tu ubicación…'); setError('');
    try {
      const place = await findPlace();
      setBusy('Guardando…');
      const eventId = read(PENDING) || newId();
      write(PENDING, eventId);
      const { data, error: failure } = await supabase.rpc('pos_mark_attendance', {
        p_token: person.token, p_location_id: locationId, p_type: nextType, p_device_id: deviceId(), p_client_event_id: eventId,
        p_code: code, p_latitude: place.lat, p_longitude: place.lng, p_accuracy: place.accuracy,
      });
      // Sin red no se sabe si se guardó: se repite con el mismo número para no marcar dos veces.
      if (failure) { if (failure.code) write(PENDING, ''); throw failure; }
      write(PENDING, '');
      setDone({ type: data?.type || nextType, at: data?.recorded_at || new Date().toISOString() });
      if (navigator.vibrate) navigator.vibrate([60, 40, 60]);
    } catch (cause: any) {
      const message = String(cause?.message || '');
      setError(/failed to fetch|networkerror|load failed/i.test(message) ? 'Sin internet. Vuelve a intentar cuando tengas señal.' : message || 'No se pudo marcar.');
    } finally { setBusy(''); }
  };
  const clock = (iso: string) => new Date(iso).toLocaleTimeString('es-EC', { timeZone: 'America/Guayaquil', hour: '2-digit', minute: '2-digit' });
  const back = user ? <Link className="attendance-back" to="/">Volver a la app</Link> : <Link className="attendance-back" to="/login">Entrar a la app</Link>;

  return <div className="attendance-app"><main>
    <div className="brand">La Cabaña</div>
    <h1>Marcar asistencia</h1>
    {!locationId ? <div className="card"><p>Primero elige tu local. Solo se hace una vez.</p><Link className="ui-btn primary" to="/login">Elegir local</Link></div>
      : done ? <div className="card attendance-done" role="status"><CircleCheck size={52} aria-hidden="true" /><b>{done.type === 'ENTRY' ? 'Entrada' : 'Salida'} marcada</b><strong>{clock(done.at)}</strong><p>{person?.name}</p></div>
      : person && nextType ? <section className="card">
        <div className="worker"><strong>{person.name}</strong><button className="link" disabled={Boolean(busy)} onClick={() => { setPerson(null); setOther(true); setNextType(null); setError(''); }}>No soy yo</button></div>
        <p className="attendance-place"><MapPin size={18} aria-hidden="true" /> {code ? 'Activa la ubicación del celular.' : 'Marca cuando estés en el local, con la ubicación del celular activada.'}</p>
        <button onClick={() => void mark()} disabled={Boolean(busy)}>{busy || (nextType === 'ENTRY' ? 'Marcar mi entrada' : 'Marcar mi salida')}</button>
        {error && <div className="status error" role="alert">{error}</div>}
      </section>
      : authLoading || (user && !other && locationId === savedLocation) ? <div className="loading"><div className="spinner" /></div>
      : <form className="card" onSubmit={login}>
        <label>Usuario{people.length ? <select value={people.some(item => item.user_id === username) ? username : ''} onChange={event => setUsername(event.target.value)}><option value="">Elige tu nombre</option>{people.map(item => <option key={item.user_id} value={item.user_id}>{item.display_name}</option>)}</select>
          : <input type="text" autoCapitalize="none" autoComplete="username" value={username.includes('-') ? '' : username} onChange={event => setUsername(event.target.value)} />}</label>
        <label>Contraseña<input type="password" autoComplete="current-password" value={password} onChange={event => setPassword(event.target.value)} /></label>
        <button type="submit" disabled={Boolean(busy)}>{busy || 'Continuar'}</button>
        {error && <div className="status error" role="alert">{error}</div>}
      </form>}
    {back}
  </main></div>;
}
