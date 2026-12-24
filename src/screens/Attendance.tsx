import { useState, useEffect } from 'react';
import { supabase } from '../lib/supabase';
import { useSearchParams } from 'react-router-dom';
import { MapPin } from 'lucide-react';

function getDeviceId(): string {
  let id = localStorage.getItem('attendance_device_id');
  if (!id) {
    id = crypto.randomUUID ? crypto.randomUUID() : Date.now() + '-' + Math.random();
    localStorage.setItem('attendance_device_id', id);
  }
  return id;
}

function getGeo(): Promise<{ lat: number; lng: number; accuracy: number } | null> {
  return new Promise((resolve) => {
    if (!navigator.geolocation) { resolve(null); return; }
    navigator.geolocation.getCurrentPosition(
      (pos) => resolve({ lat: pos.coords.latitude, lng: pos.coords.longitude, accuracy: pos.coords.accuracy }),
      () => resolve(null),
      { enableHighAccuracy: true, timeout: 8000, maximumAge: 0 }
    );
  });
}

export default function Attendance() {
  const [searchParams] = useSearchParams();
  const locationId = searchParams.get('loc');
  const urlCode = searchParams.get('code');

  const [username, setUsername] = useState('');
  const [password, setPassword] = useState('');
  const [code, setCode] = useState(urlCode || '');
  const [loginStatus, setLoginStatus] = useState('');
  const [loginLoading, setLoginLoading] = useState(false);
  const [profile, setProfile] = useState<any>(null);
  const [sessionToken, setSessionToken] = useState('');
  const [nextType, setNextType] = useState<'ENTRY' | 'EXIT'>('ENTRY');
  const [markStatus, setMarkStatus] = useState('');
  const [markLoading, setMarkLoading] = useState(false);
  const [workerName, setWorkerName] = useState('');
  const [geoStatus, setGeoStatus] = useState<'pending' | 'ok' | 'fail'>('pending');
  const [geoData, setGeoData] = useState<{ lat: number; lng: number; accuracy: number } | null>(null);

  useEffect(() => {
    getGeo().then((g) => {
      setGeoData(g);
      setGeoStatus(g ? 'ok' : 'fail');
    });
  }, []);

  async function handleLogin() {
    if (!username.trim() || !password.trim()) {
      setLoginStatus('Ingresa usuario y contraseña');
      return;
    }
    setLoginLoading(true);
    setLoginStatus('Verificando...');
    try {
      if (!locationId) throw new Error('QR inválido: falta la sucursal.');
      const { data, error } = await supabase.rpc('pos_login_session', {
        p_username: username.trim().toLowerCase(),
        p_password: password,
        p_location_id: locationId || null,
      });
      if (error) throw error;
      const loginRow = Array.isArray(data) ? data[0] : data;
      if (!loginRow?.session_token || !loginRow?.user_id) throw new Error('Usuario o clave incorrectos.');

      setSessionToken(loginRow.session_token);
      setProfile({ id: loginRow.user_id, username: loginRow.username, role: loginRow.user_role });
      setWorkerName(loginRow.username);

      // Check last attendance record
      const { data: lastRecord, error: lastError } = await supabase.rpc('pos_get_last_attendance', {
        p_token: loginRow.session_token, p_location_id: locationId, p_user_id: loginRow.user_id,
      });
      if (lastError) throw lastError;

      setNextType(lastRecord === 'ENTRY' ? 'EXIT' : 'ENTRY');
      setLoginStatus('');
    } catch (err: any) {
      setLoginStatus(err?.message || 'Credenciales incorrectas');
    } finally {
      setLoginLoading(false);
    }
  }

  async function handleMark() {
    if (!profile) return;
    setMarkLoading(true);
    setMarkStatus('Registrando...');
    try {
      // Re-fetch geolocation at mark time
      const geo = await getGeo();
      const geoToUse = geo || geoData;

      const clientEventId = localStorage.getItem('attendance_pending_event_id') || crypto.randomUUID();
      localStorage.setItem('attendance_pending_event_id', clientEventId);

      if (!locationId || !sessionToken) throw new Error('La sesión venció. Vuelve a iniciar sesión.');
      const { data, error } = await supabase.rpc('pos_mark_attendance', {
        p_token: sessionToken,
        p_location_id: locationId,
        p_type: nextType,
        p_device_id: getDeviceId(),
        p_client_event_id: clientEventId,
        p_code: code,
        p_latitude: geoToUse?.lat ?? null,
        p_longitude: geoToUse?.lng ?? null,
        p_accuracy: geoToUse?.accuracy ?? null,
      });
      if (error) throw error;
      if (data?.error) throw new Error(data.error);
      localStorage.removeItem('attendance_pending_event_id');

      setMarkStatus(`${nextType === 'ENTRY' ? 'Entrada' : 'Salida'} registrada a las ${new Date().toLocaleTimeString('es-EC', { hour: '2-digit', minute: '2-digit' })}`);
      setNextType(nextType === 'ENTRY' ? 'EXIT' : 'ENTRY');
    } catch (err: any) {
      setMarkStatus(err?.message || 'Error al registrar');
    } finally {
      setMarkLoading(false);
    }
  }

  if (profile) {
    return (
      <div className="attendance-app">
        <main>
          <div className="brand">La Cabaña</div>
          <h1>Control de asistencia</h1>
          <div className="card">
            <div className="worker">
              <div><small>Trabajador</small><br /><strong>{workerName}</strong></div>
              <span>{nextType === 'ENTRY' ? 'Próximo: entrada' : 'Próximo: salida'}</span>
            </div>
            <div className="geo-status" style={{ fontSize: 12, color: geoStatus === 'ok' ? '#34d399' : geoStatus === 'fail' ? '#fb7185' : '#b5b2a9', marginBottom: 12, textAlign: 'center' }}>
              <MapPin size={15} style={{ verticalAlign: '-3px', marginRight: 5 }} />{geoStatus === 'ok' ? 'Ubicación detectada' : geoStatus === 'fail' ? 'Activa la ubicación del celular para marcar' : 'Buscando tu ubicación…'}
              {geoData && <div style={{ fontSize: 11, color: '#888' }}>Precisión: {Math.round(geoData.accuracy)}m</div>}
            </div>
            {urlCode && (
              <div style={{ fontSize: 12, color: '#888', textAlign: 'center', marginBottom: 12 }}>
                Código de acceso verificado
              </div>
            )}
            <button onClick={handleMark} disabled={markLoading}>
              {markLoading ? 'Guardando...' : nextType === 'ENTRY' ? 'Registrar entrada' : 'Registrar salida'}
            </button>
            <button className="secondary" onClick={() => { setProfile(null); setMarkStatus(''); }}>Cerrar sesión</button>
            <div className={`status ${markStatus.includes(' registrada a las ') ? 'ok' : markLoading || !markStatus ? '' : 'error'}`}>{markStatus}</div>
          </div>
        </main>
      </div>
    );
  }

  return (
    <div className="attendance-app">
      <main>
        <div className="brand">La Cabaña</div>
        <h1>Control de asistencia</h1>
        <p>Registra tu llegada o salida desde tu celular.</p>
        <section className="card">
          <label>Usuario<input type="text" placeholder="Tu usuario" value={username} onChange={(e) => setUsername(e.target.value)} autoComplete="username" /></label>
          <label>Contraseña<input type="password" placeholder="••••" value={password} onChange={(e) => setPassword(e.target.value)} autoComplete="current-password" /></label>
          {urlCode && (
          <label>Código de acceso<input type="text" placeholder="Código de acceso" value={code} onChange={(e) => setCode(e.target.value)} maxLength={64} style={{ fontFamily: 'monospace', letterSpacing: 2 }} /></label>
          )}
          <button onClick={handleLogin} disabled={loginLoading}>{loginLoading ? 'Verificando...' : 'Ingresar'}</button>
          <div className={`status ${loginLoading || !loginStatus ? '' : 'error'}`}>{loginStatus}</div>
        </section>
      </main>
    </div>
  );
}
