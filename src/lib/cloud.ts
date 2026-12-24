import { useEffect, useState } from 'react';
import { supabase } from './supabase';

export const PWA_TOKEN_KEY = 'pwa_operator_token_v1';
export const OWNER_SESSION_KEY = 'pwa_owner_session_v1';
const EXPIRED_EVENT = 'pwa-session-expired';

export const getOperatorToken = () => localStorage.getItem(PWA_TOKEN_KEY);

/** El servidor usa varios textos para una sesión caducada; todos empiezan igual. */
const looksExpired = (message: string) => /^sesi[oó]n/i.test(message) && /(vencid|autorizad|inv[aá]lid|sin permiso)/i.test(message);

/** true: vigente y renovada · false: vencida · null: no se pudo comprobar (sin red). */
export async function touchSession(token = getOperatorToken()): Promise<boolean | null> {
  if (!token) return false;
  const { data, error } = await supabase.rpc('pos_touch_session', { p_token: token });
  if (error) return null;
  return data === true;
}

export function onSessionExpired(handler: () => void) {
  window.addEventListener(EXPIRED_EVENT, handler);
  return () => window.removeEventListener(EXPIRED_EVENT, handler);
}

// ── Estado de conexión ────────────────────────────────────────────────
let online = navigator.onLine;
const listeners = new Set<(value: boolean) => void>();
function setOnline(value: boolean) {
  if (value === online) return;
  online = value;
  listeners.forEach(listener => listener(value));
}
window.addEventListener('offline', () => setOnline(false));
window.addEventListener('online', () => setOnline(true));

export function useOnline() {
  const [value, setValue] = useState(online);
  useEffect(() => { listeners.add(setValue); setValue(online); return () => { listeners.delete(setValue); }; }, []);
  return value;
}

/**
 * Única puerta a las funciones del servidor. Antes, una sesión vencida o un
 * corte de internet solo quedaban en la consola y la pantalla seguía mostrando
 * pedidos viejos como si nada.
 */
export async function callCloud<T = any>(name: string, args: Record<string, unknown>): Promise<T> {
  const { data, error } = await supabase.rpc(name, args);
  if (!error) { setOnline(true); return data as T; }
  const message = String(error.message || '');
  if (/failed to fetch|networkerror|load failed|fetch failed/i.test(message)) {
    setOnline(false);
    throw new Error('Sin conexión a internet. Revisa la señal y vuelve a intentar.');
  }
  setOnline(true);
  if (looksExpired(message) && (await touchSession()) !== true) {
    // Con red y sin poder renovar, el propio servidor ya rechazó el token.
    window.dispatchEvent(new Event(EXPIRED_EVENT));
    throw new Error('Tu sesión venció. Ingresa de nuevo.');
  }
  if (error.code === 'PGRST202') throw new Error('Esta función todavía no está activada en el servidor.');
  throw new Error(message || 'No se pudo completar la acción.');
}
