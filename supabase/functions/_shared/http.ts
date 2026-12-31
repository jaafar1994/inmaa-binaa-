// =====================================================================
//  ما تشترك فيه الدوال التي يستدعيها المتصفح: النطاقات المسموحة، وحد المحاولات، ورسالة خطأ عامة
//  ALLOWED_ORIGINS (اختياري): نطاقات الموقع مفصولة بفاصلة. بدونه: نطاق الموقع الحالي فقط.
// =====================================================================
const ORIGINS = (Deno.env.get('ALLOWED_ORIGINS') || 'https://jaafar1994.github.io').split(',').map((s) => s.trim()).filter(Boolean);

export const cors = (req: Request): Record<string, string> => {
  const origin = req.headers.get('Origin') ?? '';
  return {
    ...(ORIGINS.includes(origin) ? { 'Access-Control-Allow-Origin': origin } : {}),
    'Vary': 'Origin',
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
  };
};

export const reply = (req: Request) => (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { ...cors(req), 'Content-Type': 'application/json', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' } });

// عنوان الجهاز كما يراه موزّع الشبكة، لا كما يرسله المتصفح
export const clientIp = (req: Request) => req.headers.get('cf-connecting-ip') ?? req.headers.get('x-forwarded-for')?.split(',')[0].trim() ?? 'unknown';

// true = مسموح. إذا تعذّر العدّ لا يُمنع الموظف من الدخول، ويُسجَّل السبب في سجل الخادم
// deno-lint-ignore no-explicit-any
export async function allow(admin: any, key: string, max: number, seconds: number): Promise<boolean> {
  const { data, error } = await admin.rpc('rate_hit', { p_key: key, p_max: max, p_seconds: seconds });
  if (error) { console.error('rate_hit', error.code); return true; }
  return data === true;
}

// التفاصيل في سجل الخادم، والمتصفح يرى رمزاً عاماً
export const logged = (where: string, e: unknown, code = 'SERVER') => {
  console.error(where, (e as Error)?.message ?? 'error');
  return { error: code };
};
