// =====================================================================
//  الدخول ببيانات نظام GRG (نفس البريد وكلمة المرور)
//  POST { email, password }
//   1) يتحقق من البريد وكلمة المرور عند نظام GRG نفسه (لا نحفظ كلمة المرور).
//   2) إن كان للموظف حساب عندنا، أو كان معتمداً في grg_approvals، يُنشأ حسابه
//      (عند الحاجة) ويُرجع رمز دخول لمرة واحدة يستخدمه المتصفح لفتح الجلسة.
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2.121.0';
import { reply, allow, clientIp, logged } from '../_shared/http.ts';

const GRG_AUTH = 'https://vmobwzfbjloznctecmbr.supabase.co/auth/v1/token?grant_type=password';
const GRG_ANON = 'sb_publishable_Z3_ZHM7ACPwkAno1rqyoXw_QW3ytC4m';

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  { auth: { persistSession: false, autoRefreshToken: false } });

Deno.serve(async (req) => {
  const json = reply(req);
  if (req.method === 'OPTIONS') return json({ ok: true });
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  let body: { email?: string; password?: string } = {};
  try { body = (await req.json()) ?? {}; } catch { /* empty */ }
  const email = String(body.email ?? '').trim().toLowerCase();
  const password = String(body.password ?? '');
  if (!email.includes('@') || email.length > 254 || !password || password.length > 200) return json({ error: 'BAD_LOGIN' }, 400);
  // حد المحاولات: 10 لكل بريد و40 لكل جهاز كل ربع ساعة (المكتب كله قد يخرج من عنوان واحد)
  const [byMail, byIp] = await Promise.all([allow(admin, `login:m:${email}`, 10, 900), allow(admin, `login:i:${clientIp(req)}`, 40, 900)]);
  if (!byMail || !byIp) return json({ error: 'TOO_MANY' }, 429);

  // 1) check the credentials with GRG itself
  const res = await fetch(GRG_AUTH, {
    method: 'POST',
    headers: { apikey: GRG_ANON, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password }),
  });
  if (!res.ok) return json({ error: 'GRG_INVALID' }, 401);
  const grg = await res.json();
  const grgEmail = String(grg?.user?.email ?? '').trim().toLowerCase();
  if (grgEmail !== email) return json({ error: 'GRG_INVALID' }, 401);

  // 2) existing account here, or an approval waiting for this e-mail
  const { data: prof } = await admin.from('profiles').select('id, active').eq('email', email).maybeSingle();
  if (prof && prof.active === false) return json({ error: 'INACTIVE' }, 403);
  if (!prof) {
    const { data: appr } = await admin.from('grg_approvals').select('email, full_name').eq('email', email).maybeSingle();
    if (!appr) return json({ error: 'NOT_APPROVED' }, 403);
    const { error } = await admin.auth.admin.createUser({
      email, password: crypto.randomUUID() + crypto.randomUUID(), email_confirm: true,
      app_metadata: { grg_verified: true },  // علامة الخادم: بها فقط يأخذ الحساب صلاحياته المعتمدة (security_audit_1.sql)
      user_metadata: { full_name: appr.full_name ?? '' },
    });
    if (error && !/already/i.test(error.message)) return json(logged('createUser', error), 400);
  }

  // 3) one-time sign-in token for the browser (no e-mail is sent)
  const { data: link, error: lErr } = await admin.auth.admin.generateLink({ type: 'magiclink', email });
  if (lErr || !link?.properties?.hashed_token) return json(logged('generateLink', lErr), 500);
  return json({ ok: true, token_hash: link.properties.hashed_token });
});
