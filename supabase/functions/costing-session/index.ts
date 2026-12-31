// =====================================================================
//  جلسة باسم المستخدم لنظام التكاليف
//  يرسل نظام التكاليف (من الخادم عنده، لا من المتصفح): الرمز السري + إيميل المستخدم أو جواله.
//  نتحقق من الرمز والحساب (وقائمة المسموح لهم إذا كانت مفعّلة) عبر costing_resolve_user،
//  ثم نرجّع جلسة Supabase عادية لهذا الحساب (access_token / refresh_token) بنفس صلاحياته ونفس قواعد RLS.
//  POST { token, email?, mobile? }  →  { access_token, refresh_token, expires_at, user_id, email }
//  لا ترويسات CORS هنا عمداً: من يملك الرمز يفتح جلسة أي موظف، فلا يجوز أن يصل الرمز إلى متصفح.
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2.121.0';
import { clientIp, logged } from '../_shared/http.ts';

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });

const URL_ = Deno.env.get('SUPABASE_URL')!;
const SERVICE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const ANON = Deno.env.get('SUPABASE_ANON_KEY')!;
const opts = { auth: { persistSession: false, autoRefreshToken: false } };
const KNOWN = ['invalid token', 'NO_ACCOUNT', 'NOT_LINKED', 'MOBILE_NOT_UNIQUE'];

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  let body: { token?: string; email?: string; mobile?: string };
  try { body = await req.json(); } catch { return json({ error: 'BAD_JSON' }, 400); }
  if (!body?.token) return json({ error: 'invalid token' }, 401);

  const admin = createClient(URL_, SERVICE, opts);
  const { data: uid, error } = await admin.rpc('costing_resolve_user', {
    p_token: body.token, p_email: body.email ?? null, p_mobile: body.mobile ?? null,
  });
  if (error || !uid) {
    const msg = error?.message || 'NO_ACCOUNT';
    console.warn('costing-session refused', KNOWN.includes(msg) ? msg : 'error', clientIp(req));
    if (!KNOWN.includes(msg)) return json(logged('costing_resolve_user', error), 500);
    return json({ error: msg }, msg === 'invalid token' ? 401 : 403);
  }

  const { data: u, error: ue } = await admin.auth.admin.getUserById(uid as string);
  if (ue || !u?.user?.email) return json({ error: 'NO_ACCOUNT' }, 403);

  // magic-link token made on the server and used at once (no e-mail is sent)
  const { data: link, error: le } = await admin.auth.admin.generateLink({ type: 'magiclink', email: u.user.email });
  if (le || !link?.properties?.hashed_token) return json(logged('generateLink', le, 'LINK_FAILED'), 500);
  const pub = createClient(URL_, ANON, opts);
  const { data: s, error: se } = await pub.auth.verifyOtp({ type: 'magiclink', token_hash: link.properties.hashed_token });
  if (se || !s?.session) return json(logged('verifyOtp', se, 'SESSION_FAILED'), 500);

  return json({
    access_token: s.session.access_token,
    refresh_token: s.session.refresh_token,
    expires_at: s.session.expires_at,
    user_id: uid,
    email: u.user.email,
  });
});
