// =====================================================================
//  إنشاء حساب فوري لموظف GRG معتمد (مدير النظام فقط)
//  POST { email, password, full_name? }
//   - email: بريد الموظف، أو معرّف الهاتف 965XXXXXXXX@phone.grc2000.com
//   - لازم يكون البريد معتمداً في grg_approvals، فيأخذ الحساب الدور والصلاحيات
//     المعتمدة تلقائياً عبر handle_new_user.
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
  const { data: ok } = await admin.rpc('backup_is_admin', { p_uid: data.user.id });
  return ok === true;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return json({ ok: true });
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  if (!(await isAdmin(req))) return json({ error: 'NOT_ADMIN' }, 403);
  let body: { email?: string; password?: string; full_name?: string } = {};
  try { body = await req.json(); } catch { /* empty */ }
  const email = String(body.email ?? '').trim().toLowerCase();
  const password = String(body.password ?? '');
  if (!email.includes('@')) return json({ error: 'BAD_EMAIL' }, 400);
  if (password.length < 6) return json({ error: 'WEAK_PASSWORD' }, 400);
  const { data: appr } = await admin.from('grg_approvals').select('email, full_name, used_at').eq('email', email).maybeSingle();
  if (!appr) return json({ error: 'NOT_APPROVED' }, 400);
  if (appr.used_at) return json({ error: 'ALREADY_REGISTERED' }, 409);
  const { error } = await admin.auth.admin.createUser({
    email, password, email_confirm: true,
    user_metadata: { full_name: String(body.full_name ?? appr.full_name ?? '').trim() },
  });
  if (error) return json({ error: /already/i.test(error.message) ? 'ALREADY_REGISTERED' : error.message }, 400);
  return json({ ok: true });
});
