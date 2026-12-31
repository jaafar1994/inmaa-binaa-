// =====================================================================
//  إرسال التنبيهات إلى أجهزة الموظفين والموقع مغلق (Web Push)
//  تستدعيها قاعدة البيانات فقط (x-push-secret بالسر المحفوظ في vault):
//  POST { ids: [أرقام الإشعارات] }  أو  { test: رقم الجهاز }  أو  {} لتوليد المفاتيح أول مرة
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2.121.0';
import webpush from 'npm:web-push@3.6.7';

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  { auth: { persistSession: false, autoRefreshToken: false } });

type Keys = { publicKey: string; privateKey: string };
type Sub = { id: number; endpoint: string; p256dh: string; auth: string };

async function rpc<T>(name: string, args?: Record<string, unknown>): Promise<T> {
  const { data, error } = await admin.rpc(name, args);
  if (error) throw new Error(`${name}: ${error.message}`);
  return data as T;
}

async function vapid(): Promise<Keys> {
  return (await rpc<Keys | null>('push_vapid'))
    ?? await rpc<Keys>('push_vapid_init', { p_keys: webpush.generateVAPIDKeys() });
}

async function post(sub: Sub, payload: unknown, keys: Keys): Promise<Response> {
  const r = webpush.generateRequestDetails(
    { endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth } }, JSON.stringify(payload),
    { vapidDetails: { subject: Deno.env.get('SUPABASE_URL')!, ...keys }, TTL: 2 * 86400, urgency: 'high' });
  return await fetch(r.endpoint, { method: 'POST', headers: r.headers as Record<string, string>, body: r.body, redirect: 'manual' });
}

async function send(sub: Sub, payload: unknown, keys: Keys): Promise<boolean> {
  let error = '';
  try {
    let res = await post(sub, payload, keys);
    if (res.status === 429 || res.status >= 500) {  // busy: one more try
      await res.body?.cancel();
      await new Promise((r) => setTimeout(r, 2000));
      res = await post(sub, payload, keys);
    }
    if (res.ok) {
      await res.body?.cancel();
      await admin.from('push_subscriptions').update({ last_ok_at: new Date().toISOString(), last_error: null }).eq('id', sub.id);
      return true;
    }
    error = `${res.status} ${(await res.text()).slice(0, 200)}`;
    if (res.status === 404 || res.status === 410) {  // the device unsubscribed
      await admin.from('push_subscriptions').delete().eq('id', sub.id);
      return false;
    }
  } catch (e) { error = String(e).slice(0, 200); }
  console.error(`push ${sub.id}: ${error}`);
  await admin.from('push_subscriptions').update({ last_error: error }).eq('id', sub.id);
  return false;
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  const secret = await rpc<string | null>('push_secret');
  if (!secret || req.headers.get('x-push-secret') !== secret) return json({ error: 'NOT_ALLOWED' }, 403);

  const { ids, test } = await req.json();
  const keys = await vapid();
  let jobs: Promise<boolean>[] = [];

  if (test) {
    const { data: s } = await admin.from('push_subscriptions').select('id, endpoint, p256dh, auth, lang').eq('id', test).maybeSingle();
    if (s) {
      jobs = [send(s, {
        title: s.lang === 'en' ? 'Alerts enabled ✓' : 'تم تفعيل التنبيهات ✓',
        body: s.lang === 'en' ? 'You will get alerts on this device even when the site is closed.' : 'ستصلك التنبيهات على هذا الجهاز حتى والموقع مغلق.',
        link: '#/dashboard', tag: 'welcome', lang: s.lang, always: true,
      }, keys)];
    }
  } else if (Array.isArray(ids) && ids.length) {
    // deno-lint-ignore no-explicit-any
    const rows = await rpc<any[]>('push_batch', { p_ids: ids });
    jobs = rows.map((r) => send({ id: r.sub_id, endpoint: r.endpoint, p256dh: r.p256dh, auth: r.auth }, {
      title: r.lang === 'en' ? r.title_en || r.title_ar : r.title_ar,
      body: r.body || '', link: r.link || '#/dashboard', tag: `n${r.notif_id}`, lang: r.lang,
    }, keys));
  }
  const done = await Promise.all(jobs);
  return json({ ok: true, sent: done.filter(Boolean).length, failed: done.filter((x) => !x).length });
});
