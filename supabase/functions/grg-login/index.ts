// =====================================================================
//  الدخول ببيانات نظام GRG (نفس البريد وكلمة المرور)
//  POST { email, password }
//   1) يتحقق من البريد وكلمة المرور عند نظام GRG نفسه (لا نحفظ كلمة المرور).
//   2) إن كان للموظف حساب عندنا، أو كان معتمداً في grg_approvals، يُنشأ حسابه
//      (عند الحاجة) ويُرجع رمز دخول لمرة واحدة يستخدمه المتصفح لفتح الجلسة.
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2';

const GRG_AUTH = 'https://vmobwzfbjloznctecmbr.supabase.co/auth/v1/token?grant_type=password';
const GRG_ANON = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InZtb2J3emZiamxvem5jdGVjbWJyIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTcxNDgxNzEsImV4cCI6MjExMjcyNDE3MX0.Aad4RFpsP68Vq-acQfM2T8OMYr0gan83cF_NxtQcMFM';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  { auth: { persistSession: false, autoRefreshToken: false } });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return json({ ok: true });
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  let body: { email?: string; password?: string } = {};
  try { body = await req.json(); } catch { /* empty */ }
  const email = String(body.email ?? '').trim().toLowerCase();
  const password = String(body.password ?? '');
  if (!email.includes('@') || !password) return json({ error: 'BAD_LOGIN' }, 400);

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
      user_metadata: { full_name: appr.full_name ?? '' },
    });
    if (error && !/already/i.test(error.message)) return json({ error: error.message }, 400);
  }

  // 3) one-time sign-in token for the browser (no e-mail is sent)
  const { data: link, error: lErr } = await admin.auth.admin.generateLink({ type: 'magiclink', email });
  if (lErr || !link?.properties?.hashed_token) return json({ error: lErr?.message ?? 'LINK' }, 500);
  return json({ ok: true, token_hash: link.properties.hashed_token });
});
