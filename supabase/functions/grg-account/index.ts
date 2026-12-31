// Purchasing project (kbmqlzoedtzqybbltery), NOT the GRG project. Deployed there as «grg-account», verify_jwt off.
// Opens the account of a GRG employee in this system the moment GRG grants him permissions here, so that he does
// not have to sign up himself (owner's choice, 29 Dec 2026). It does only this:
//   - the caller proves itself with the link token (the same one every costing_* function checks);
//   - an account is made ONLY for an e-mail that has a grant waiting in grg_approvals (written by costing_perm_set);
//   - the account gets a long random password nobody sees: he works through GRG (function grg-login).
//   - app_metadata.grg_verified tells the database that the server made this account, so it takes the waiting grant
//     (grg_verified_user in security_audit_1.sql). A visitor who signs up with the same e-mail cannot write that mark.
import { createClient } from 'npm:@supabase/supabase-js@2.121.0';
import { logged } from '../_shared/http.ts';

const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { 'Content-Type': 'application/json' } });

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json({ message: 'POST only' }, 405);
  let b: { p_token?: string; p_email?: string; p_name?: string };
  try { b = await req.json(); } catch { return json({ message: 'BAD_BODY' }, 400); }
  const mail = String(b?.p_email ?? '').trim().toLowerCase();
  if (!b?.p_token || mail.length > 254 || !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(mail)) return json({ message: 'BAD_INPUT' }, 400);
  const url = Deno.env.get('SUPABASE_URL')!;
  // the token is checked by the database itself, as for every other call of the link
  const anon = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, { auth: { persistSession: false } });
  const t = await anon.rpc('costing_perm_people', { p_token: b.p_token });
  if (t.error) return json({ message: /invalid token/i.test(t.error.message) ? 'invalid token' : 'LINK_FAILED' }, 401);
  const sb = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false, autoRefreshToken: false } });
  const had = await sb.from('profiles').select('id').eq('email', mail).maybeSingle();
  if (had.data) return json({ ok: true, created: false, exists: true });
  const g = await sb.from('grg_approvals').select('email,full_name,used_at').eq('email', mail).maybeSingle();
  if (g.error) return json({ message: 'READ_FAILED' }, 500);
  if (!g.data || g.data.used_at) return json({ message: 'NO_GRANT' }, 409);
  const pw = Array.from(crypto.getRandomValues(new Uint8Array(32)), (x) => x.toString(16).padStart(2, '0')).join('') + 'Aa!';
  const name = String(b.p_name ?? '').trim().slice(0, 200) || g.data.full_name || mail.split('@')[0];
  const c = await sb.auth.admin.createUser({ email: mail, password: pw, email_confirm: true,
    app_metadata: { grg_verified: true }, user_metadata: { full_name: name, by: 'GRG' } });
  if (c.error) {
    if (/already|registered|exists/i.test(c.error.message)) return json({ ok: true, created: false, exists: true });
    logged('createUser', c.error);
    return json({ message: 'CREATE_FAILED' }, 500);
  }
  return json({ ok: true, created: true });
});
