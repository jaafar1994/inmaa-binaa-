// =====================================================================
//  دليل موظفي GRG (قراءة فقط) — عبر الخادم
//  الرمز السري للدليل محفوظ في Vault (grg_directory_token) ولا يصل للمتصفح.
//  POST { email? }
//   - مدير النظام (جلسة مسجّلة): يرجع الدليل كامل (الموظفون الفعّالون).
//   - غير المدير / صفحة التسجيل: لازم يرسل email، ويرجع الاسم فقط لهذا الإيميل.
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2';

const GRG_URL = 'https://vmobwzfbjloznctecmbr.supabase.co/rest/v1/rpc/employee_directory';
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

type Emp = { email?: string; name?: string; status?: string; end_date?: string | null; [k: string]: unknown };
let cache: { at: number; list: Emp[] } | null = null;

async function directory(): Promise<Emp[]> {
  if (cache && Date.now() - cache.at < 1_000) return cache.list; // live: refetch at most once a second
  const { data: token } = await admin.rpc('grg_directory_token');
  if (!token) return [];
  const res = await fetch(GRG_URL, {
    method: 'POST',
    headers: { apikey: GRG_ANON, Authorization: `Bearer ${GRG_ANON}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ p_token: token }),
  });
  if (!res.ok) return cache?.list ?? [];
  const data = await res.json();
  const list = (Array.isArray(data) ? data : data?.employees ?? [])
    .filter((e: Emp) => e && e.status !== 'inactive' && !e.end_date);
  cache = { at: Date.now(), list };
  return list;
}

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
  let body: { email?: string } = {};
  try { body = await req.json(); } catch { /* empty body */ }
  try {
    if (await isAdmin(req)) return json(await directory());
    const email = String(body.email ?? '').trim().toLowerCase();
    if (!email.includes('@')) return json([]);
    const emp = (await directory()).find((e) => String(e.email ?? '').trim().toLowerCase() === email);
    return json(emp ? [{ email: emp.email, name: emp.name }] : []);
  } catch {
    return json([]);
  }
});
