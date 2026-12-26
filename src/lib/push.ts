import { useEffect, useState } from 'react';
import { callCloud, getOperatorToken } from './cloud';

/** on: activas · off: se pueden activar · blocked: bloqueadas en el celular · install: iPhone sin instalar · none: no disponibles. */
export type PushState = 'loading' | 'on' | 'off' | 'blocked' | 'install' | 'none';
const WANTED_KEY = 'pwa_push_on';
const isIos = /iphone|ipad|ipod/i.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const installed = () => window.matchMedia('(display-mode: standalone)').matches || (navigator as any).standalone === true;
const supported = () => 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window;

let state: PushState = 'loading';
const listeners = new Set<(value: PushState) => void>();
const setState = (value: PushState) => { state = value; listeners.forEach(listener => listener(value)); };
const wanted = () => { try { return localStorage.getItem(WANTED_KEY) === '1'; } catch { return false; } };
const setWanted = (value: boolean) => { try { if (value) localStorage.setItem(WANTED_KEY, '1'); else localStorage.removeItem(WANTED_KEY); } catch { /* sin almacenamiento */ } };

export function usePushState() {
  const [value, setValue] = useState(state);
  useEffect(() => { listeners.add(setValue); setValue(state); return () => { listeners.delete(setValue); }; }, []);
  return value;
}

const keyBytes = (key: string) => Uint8Array.from(atob(key.replace(/-/g, '+').replace(/_/g, '/')), char => char.charCodeAt(0));
async function register() {
  const registration = await navigator.serviceWorker.ready;
  let subscription = await registration.pushManager.getSubscription();
  if (!subscription) {
    const key = await callCloud<string>('pos_push_public_key', {});
    subscription = await registration.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: keyBytes(key) });
  }
  const { endpoint, keys } = subscription.toJSON();
  await callCloud('pos_push_subscribe', { p_token: getOperatorToken(), p_endpoint: endpoint, p_p256dh: keys?.p256dh, p_auth: keys?.auth });
}

/** Al entrar, une este celular con quien inició sesión. */
export async function syncPush() {
  if (!supported()) { setState(isIos && !installed() ? 'install' : 'none'); return; }
  if (Notification.permission === 'denied') { setState('blocked'); return; }
  if (Notification.permission !== 'granted' || !wanted()) { setState('off'); return; }
  try { await register(); setState('on'); } catch (error) { console.warn('[avisos]', error); setState('off'); }
}
/** Debe llamarse desde un toque: el celular pide permiso solo así. */
export async function enablePush() {
  const permission = await Notification.requestPermission();
  if (permission !== 'granted') { setState(permission === 'denied' ? 'blocked' : 'off'); return false; }
  await register();
  setWanted(true); setState('on');
  return true;
}
const currentEndpoint = async () => (await (await navigator.serviceWorker.getRegistration())?.pushManager.getSubscription())?.endpoint;
/** Al cerrar sesión este celular deja de recibir avisos de esa persona. */
export async function detachPush() {
  try { const endpoint = supported() ? await currentEndpoint() : null; if (endpoint) await callCloud('pos_push_unsubscribe', { p_endpoint: endpoint }); } catch { /* sin red */ }
}
export async function disablePush() { await detachPush(); setWanted(false); setState('off'); }
export async function testPush() { await callCloud('pos_push_test', { p_token: getOperatorToken(), p_endpoint: await currentEndpoint() }); }
