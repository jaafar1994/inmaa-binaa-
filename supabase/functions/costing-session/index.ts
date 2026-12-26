// =====================================================================
//  جلسة باسم المستخدم لنظام التكاليف
//  يرسل نظام التكاليف (من الخادم عنده): الرمز السري + إيميل المستخدم أو جواله.
//  نتحقق من الرمز والحساب (وقائمة المسموح لهم إذا كانت مفعّلة) عبر costing_resolve_user،
//  ثم نرجّع جلسة Supabase عادية لهذا الحساب (access_token / refresh_token).
//  بهذه الجلسة يستخدم نظام التكاليف نفس جداول ودوال هذا النظام، بنفس صلاحيات المستخدم
//  ونفس قواعد RLS والقسائم المسموحة له — بالضبط كأنه فتح النظام بنفسه.
//  الجلسة تُسجَّل في mfa_sessions: من فعّل رمز التحقق في الموقع يبقى يعمل من برنامج GRG بدون رمز.
//  POST { token, email?, mobile? }  →  { access_token, refresh_token, expires_at, user_id, email }
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

const URL_ = Deno.env.get('SUPABASE_URL')!;
const SERVICE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const ANON = Deno.env.get('SUPABASE_ANON_KEY')!;
const opts = { auth: { persistSession: false, autoRefreshToken: false } };

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return json({ ok: true });
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  let body: { token?: string; email?: string; mobile?: string };
  try { body = await req.json(); } catch { return json({ error: 'BAD_JSON' }, 400); }
  if (!body.token) return json({ error: 'invalid token' }, 401);

  const admin = createClient(URL_, SERVICE, opts);
  const { data: uid, error } = await admin.rpc('costing_resolve_user', {
    p_token: body.token, p_email: body.email ?? null, p_mobile: body.mobile ?? null,
  });
  if (error || !uid) {
    const msg = error?.message || 'NO_ACCOUNT';
    return json({ error: msg }, msg === 'invalid token' ? 401 : 403);
  }

  const { data: u, error: ue } = await admin.auth.admin.getUserById(uid as string);
  if (ue || !u?.user?.email) return json({ error: 'NO_ACCOUNT' }, 403);

  // magic-link token made on the server and used at once (no e-mail is sent)
  const { data: link, error: le } = await admin.auth.admin.generateLink({ type: 'magiclink', email: u.user.email });
  if (le || !link?.properties?.hashed_token) return json({ error: le?.message || 'LINK_FAILED' }, 500);
  const pub = createClient(URL_, ANON, opts);
  const { data: s, error: se } = await pub.auth.verifyOtp({ type: 'magiclink', token_hash: link.properties.hashed_token });
  if (se || !s?.session) return json({ error: se?.message || 'SESSION_FAILED' }, 500);

  const part = s.session.access_token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
  const { session_id } = JSON.parse(atob(part));
  const { error: me } = await admin.rpc('mfa_mark_grg', { p_session: session_id, p_user: uid });
  if (me) console.error('mfa_mark_grg', me.message);

  return json({
    access_token: s.session.access_token,
    refresh_token: s.session.refresh_token,
    expires_at: s.session.expires_at,
    user_id: uid,
    email: u.user.email,
  });
});
