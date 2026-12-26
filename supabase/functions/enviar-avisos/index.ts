// Envía los avisos al celular. La base llama con el id de un aviso pendiente; cada id sirve una sola vez,
// así que llamar desde afuera sin un id válido no hace nada.
import webpush from 'npm:web-push@3.6.7';
import { createClient } from 'npm:@supabase/supabase-js@2';

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
let keys: { publicKey: string; privateKey: string } | null = null;

async function loadKeys() {
  if (keys) return keys;
  let { data, error } = await db.rpc('push_keys');
  if (error) throw error;
  if (!data) {
    const made = webpush.generateVAPIDKeys();
    ({ data, error } = await db.rpc('push_keys', { p_public: made.publicKey, p_private: made.privateKey }));
    if (error) throw error;
  }
  return keys = data;
}
const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method !== 'POST') return reply({ ok: false }, 405);
  try {
    const { publicKey, privateKey } = await loadKeys();
    const { id } = await req.json().catch(() => ({}));
    if (!/^[0-9a-f-]{36}$/.test(String(id || ''))) return reply({ ok: true, sent: 0 });
    const { data: messages, error } = await db.rpc('push_claim', { p_id: id });
    if (error) throw error;
    const gone: string[] = [];
    let sent = 0;
    await Promise.all((messages || []).map(async (m: any) => {
      try {
        const details = webpush.generateRequestDetails(
          { endpoint: m.endpoint, keys: { p256dh: m.p256dh, auth: m.auth } },
          JSON.stringify({ title: m.title, body: m.body, tag: m.tag }),
          { TTL: m.ttl, urgency: 'high', vapidDetails: { subject: 'https://lacabanapos-pwa.vercel.app', publicKey, privateKey } },
        );
        const res = await fetch(details.endpoint, { method: 'POST', headers: details.headers as Record<string, string>, body: details.body as unknown as BodyInit });
        if (res.ok) sent++;
        else {
          if (res.status === 404 || res.status === 410) gone.push(m.id);
          console.warn('aviso rechazado', new URL(m.endpoint).host, res.status, (await res.text()).slice(0, 200));
        }
      } catch (e) { console.error('aviso falló', String(e)); }
    }));
    if (gone.length) await db.rpc('push_drop', { p_ids: gone });
    return reply({ ok: true, sent, gone: gone.length });
  } catch (e) {
    console.error(e);
    return reply({ ok: false }, 500);
  }
});

