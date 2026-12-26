// =====================================================================
//  تفعيل موظف GRG المعتمد فوراً (مدير النظام فقط)
//  POST { email }  — بريد الموظف أو معرّف الهاتف 965XXXXXXXX@phone.grc2000.com
//  يُنشئ حسابه في النظام لحظة الاعتماد، فيأخذ الدور والصلاحيات المعتمدة عبر handle_new_user.
//  كلمة المرور عشوائية ولا يعرفها أحد؛ الموظف يدخل ببيانات GRG (دالة grg-login).
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  { auth: { persistSession: false, autoRefreshToken: false } });

async function isAdmin(req: Request): Promise<boolean> {
  const jwt = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
  if (!jwt) return false;
  const { data } = await admin.auth.getUser(jwt);
  if (!data?.user) return false;
  // حساب مفعّل عليه رمز التحقق: كلمة السر وحدها لا تكفي هنا أيضاً (supabase/mfa_login.sql)
  const mfa = await fetch(`${Deno.env.get('SUPABASE_URL')}/rest/v1/rpc/mfa_status`, {
    method: 'POST', headers: { apikey: Deno.env.get('SUPABASE_ANON_KEY')!, Authorization: `Bearer ${jwt}`, 'Content-Type': 'application/json' }, body: '{}',
  }).then((r) => r.json()).catch(() => null);
  if (mfa?.ok !== true) return false;
  const { data: ok } = await admin.rpc('backup_is_admin', { p_uid: data.user.id });
  return ok === true;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return json({ ok: true });
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  if (!(await isAdmin(req))) return json({ error: 'NOT_ADMIN' }, 403);
  let body: { email?: string } = {};
  try { body = await req.json(); } catch { /* empty */ }
  const email = String(body.email ?? '').trim().toLowerCase();
  if (!email.includes('@')) return json({ error: 'BAD_EMAIL' }, 400);
  const { data: appr } = await admin.from('grg_approvals').select('email, full_name, used_at').eq('email', email).maybeSingle();
  if (!appr) return json({ error: 'NOT_APPROVED' }, 400);
  const { data: prof } = await admin.from('profiles').select('id').eq('email', email).maybeSingle();
  if (prof) return json({ ok: true, existed: true });
  const { error } = await admin.auth.admin.createUser({
    email, password: crypto.randomUUID() + crypto.randomUUID(), email_confirm: true,
    user_metadata: { full_name: appr.full_name ?? '' },
  });
  if (error && !/already/i.test(error.message)) return json({ error: error.message }, 400);
  return json({ ok: true });
});
