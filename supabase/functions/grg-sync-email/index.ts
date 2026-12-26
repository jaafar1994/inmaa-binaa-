// =====================================================================
//  توحيد البريد مع دليل GRG (مدير النظام فقط)
//  القاعدة: بريد الموظف في نظامنا = بريده في دليل GRG.
//  لكل موظف في الدليل له بريد ورقم هاتف: إذا وُجد عندنا مستخدم بنفس الرقم (واتساب)
//  وبريده مختلف، يُغيَّر بريد حسابه إلى بريد GRG تلقائياً (تبقى بياناته وكلمة مروره).
//  POST {}  → { ok, changed: [{ from, to }] }
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2';

const GRG_URL = 'https://vmobwzfbjloznctecmbr.supabase.co/rest/v1/rpc/employee_directory';
const GRG_ANON = 'sb_publishable_Z3_ZHM7ACPwkAno1rqyoXw_QW3ytC4m';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  { auth: { persistSession: false, autoRefreshToken: false } });

// same rule as the site: digits only, 00 prefix dropped, 8-digit Kuwaiti numbers get 965
const waNumber = (v: unknown) => {
  let d = String(v ?? '').replace(/[٠-٩]/g, (x) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(x))).replace(/\D/g, '');
  if (d.startsWith('00')) d = d.slice(2);
  if (d.length === 8) d = `965${d}`;
  return d.length >= 10 ? d : '';
};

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

  const { data: token } = await admin.rpc('grg_directory_token');
  if (!token) return json({ error: 'NO_TOKEN' }, 500);
  const res = await fetch(GRG_URL, {
    method: 'POST',
    headers: { apikey: GRG_ANON, 'Content-Type': 'application/json' },
    body: JSON.stringify({ p_token: token }),
  });
  if (!res.ok) return json({ error: 'GRG_DOWN' }, 502);
  const data = await res.json();
  const emps = (Array.isArray(data) ? data : data?.employees ?? [])
    .filter((e: any) => e && e.status !== 'inactive' && !e.end_date && String(e.email ?? '').includes('@') && waNumber(e.mobile));

  const { data: profs } = await admin.from('profiles').select('id, email, full_name, whatsapp, role');
  const changed: { from: string; to: string }[] = [];
  for (const e of emps) {
    const to = String(e.email).trim().toLowerCase();
    if ((profs ?? []).some((p) => String(p.email ?? '').toLowerCase() === to)) continue; // already used
    const hits = (profs ?? []).filter((p) => waNumber(p.whatsapp) && waNumber(p.whatsapp) === waNumber(e.mobile));
    if (hits.length !== 1) continue; // no match, or the same number on two accounts: leave it
    const p = hits[0];
    // let the new domain through the allowed-domains check (marked as used: no new account is made)
    await admin.from('grg_approvals').upsert({ email: to, full_name: p.full_name, whatsapp: String(e.mobile), role: p.role, used_at: new Date().toISOString() });
    const { error } = await admin.auth.admin.updateUserById(p.id, { email: to, email_confirm: true });
    if (!error) { changed.push({ from: p.email, to }); p.email = to; }
  }
  return json({ ok: true, changed });
});
