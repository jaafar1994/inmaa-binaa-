-- =====================================================================
--  رمز التحقق الثاني عند الدخول (تطبيق الرموز في الجوال)
--  • من فعّل الرمز لحسابه: قاعدة البيانات نفسها ترفض أي قراءة أو كتابة بكلمة السر وحدها،
--    حتى لو تجاوز أحد شاشة الموقع. ومن لم يفعّله لا يتغير عليه شيء.
--  • رموز استرجاع: 10 رموز، كل رمز يُستخدم مرة واحدة إذا ضاع الجوال (محفوظة مشفّرة).
--    5 محاولات خاطئة توقف رموز الاسترجاع 15 دقيقة.
--  • مدير النظام يقدر يلغي رمز المدير العام إذا ضاع جواله ورموزه.
--  • جلسات برنامج GRG (دالة costing-session بالرمز السري) مستثناة: لا توجد فيها شاشة رمز.
--  يمكن تشغيله أكثر من مرة. طريقة الإلغاء والطوارئ في آخر الملف.
-- =====================================================================

create table if not exists public.mfa_recovery_codes (
  user_id uuid not null references auth.users(id) on delete cascade,
  code_hash text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, code_hash)
);
create table if not exists public.mfa_attempts (
  user_id uuid primary key references auth.users(id) on delete cascade,
  fails int not null default 0,
  locked_until timestamptz
);
-- sessions let through without the app code: 'grg' (made by costing-session) or 'backup' (a recovery code was used).
-- No foreign key to auth.sessions on purpose: a verified code makes Supabase drop the user's other
-- sessions, and a GRG screen that is open must keep working until its access token ends (an hour at most).
create table if not exists public.mfa_sessions (
  session_id uuid primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('grg', 'backup')),
  created_at timestamptz not null default now()
);
create index if not exists mfa_sessions_user on public.mfa_sessions (user_id);
-- no policies: nobody reads or writes them through the API
alter table public.mfa_recovery_codes enable row level security;
alter table public.mfa_attempts enable row level security;
alter table public.mfa_sessions enable row level security;
revoke all on public.mfa_recovery_codes, public.mfa_attempts, public.mfa_sessions from anon, authenticated;

create or replace function public.mfa_enrolled(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from auth.mfa_factors f where f.user_id = p_uid and f.status = 'verified')
$$;

-- may this request use the account? (kinds: which marked sessions count besides the app code)
create or replace function public.mfa_pass(p_kinds text[])
returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is null
      or coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
      or not public.mfa_enrolled(auth.uid())
      or exists (select 1 from public.mfa_sessions s
                  where s.session_id = nullif(auth.jwt() ->> 'session_id', '')::uuid
                    and s.user_id = auth.uid() and s.kind = any(p_kinds))
$$;
create or replace function public.mfa_ok()
returns boolean language sql stable security definer set search_path = public as $$
  select public.mfa_pass(array['grg', 'backup'])
$$;

-- ---- البوابة: تعمل قبل كل طلب يصل إلى قاعدة البيانات من الموقع أو من أي برنامج ----
create or replace function public.mfa_gate()
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(current_setting('request.path', true), '') in ('/rpc/mfa_status', '/rpc/mfa_use_code') then return; end if;
  if not public.mfa_ok() then
    raise sqlstate 'PT403' using message = 'MFA_REQUIRED';
  end if;
end $$;

-- ---- حالة الحساب الحالي ----
create or replace function public.mfa_status()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('ok', auth.uid() is not null and public.mfa_ok(),
    'on', public.mfa_enrolled(auth.uid()),
    'left', (select count(*) from public.mfa_recovery_codes c where c.user_id = auth.uid()))
$$;

create or replace function public.mfa_hash(p_uid uuid, p_code text)
returns text language sql immutable set search_path = public as $$
  select encode(sha256(convert_to(p_uid::text || ':' || regexp_replace(upper(coalesce(p_code, '')), '[^A-Z0-9]', '', 'g'), 'UTF8')), 'hex')
$$;

-- ---- رموز استرجاع جديدة (تلغي القديمة، وتظهر مرة واحدة فقط) ----
create or replace function public.mfa_new_codes()
returns text[] language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  abc constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';   -- 32 letters, no 0/O/1/I
  codes text[] := '{}'; b bytea; c text;
begin
  if auth.uid() is null or not public.mfa_pass(array['backup']) then raise exception 'NOT_ALLOWED'; end if;
  delete from mfa_recovery_codes where user_id = auth.uid();
  for i in 1..10 loop
    b := gen_random_bytes(8); c := '';
    for j in 0..7 loop
      c := c || substr(abc, get_byte(b, j) % 32 + 1, 1) || case when j = 3 then '-' else '' end;
    end loop;
    codes := codes || c;
    insert into mfa_recovery_codes (user_id, code_hash) values (auth.uid(), mfa_hash(auth.uid(), c));
  end loop;
  return codes;
end $$;

-- ---- الدخول برمز استرجاع بدل الجوال (بعد كلمة السر) ----
create or replace function public.mfa_use_code(p_code text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a mfa_attempts; sid uuid := nullif(auth.jwt() ->> 'session_id', '')::uuid; n int;
begin
  if auth.uid() is null or sid is null then raise exception 'NOT_ALLOWED'; end if;
  insert into mfa_attempts (user_id) values (auth.uid()) on conflict do nothing;
  select * into a from mfa_attempts where user_id = auth.uid() for update;   -- one try at a time
  if a.locked_until > now() then return jsonb_build_object('ok', false, 'locked', true); end if;
  delete from mfa_recovery_codes where user_id = auth.uid() and code_hash = mfa_hash(auth.uid(), p_code);
  get diagnostics n = row_count;
  if n = 0 then   -- returned, not raised: an exception would undo the count
    update mfa_attempts set fails = case when a.fails >= 4 then 0 else a.fails + 1 end,
           locked_until = case when a.fails >= 4 then now() + interval '15 minutes' end where user_id = auth.uid();
    return jsonb_build_object('ok', false, 'locked', a.fails >= 4);
  end if;
  update mfa_attempts set fails = 0, locked_until = null where user_id = auth.uid();
  insert into mfa_sessions (session_id, user_id, kind) values (sid, auth.uid(), 'backup')
    on conflict (session_id) do update set kind = 'backup';
  select count(*) into n from mfa_recovery_codes where user_id = auth.uid();
  perform notify_users(array[auth.uid()], 'security', 'تم الدخول برمز استرجاع', 'A recovery code was used to sign in',
    'المتبقي من رموز الاسترجاع: ' || n || '. إذا لم تكن أنت، غيّر كلمة السر فوراً.', '#/settings');
  return jsonb_build_object('ok', true, 'left', n);
end $$;

-- ---- إيقاف الرمز: لنفسي (p_user فارغ)، أو يلغيه مدير النظام لحساب آخر ضاع جواله ----
create or replace function public.mfa_reset(p_user uuid default null)
returns void language plpgsql volatile security definer set search_path = public as $$
declare target uuid := coalesce(p_user, auth.uid());
begin
  if auth.uid() is null or not public.mfa_pass(array['backup']) then raise exception 'NOT_ALLOWED'; end if;
  if target <> auth.uid() and not has_role(array['admin']) then raise exception 'NOT_ALLOWED'; end if;
  delete from auth.mfa_factors where user_id = target;
  delete from mfa_recovery_codes where user_id = target;
  delete from mfa_attempts where user_id = target;
  -- devices let in by a recovery code must sign in again; for another account the GRG screens too
  delete from mfa_sessions where user_id = target and (kind = 'backup' or target <> auth.uid());
  if target <> auth.uid() then
    delete from auth.sessions where user_id = target;   -- the lost phone may still be signed in
    perform notify_users(array[target], 'security', 'ألغى مدير النظام رمز التحقق لحسابك', 'The administrator removed your verification code',
      'فعّله من جديد من صفحة الإعدادات.', '#/settings');
  end if;
end $$;

-- ---- لمدير النظام: من فعّل الرمز من الحسابات الحساسة ----
create or replace function public.mfa_people()
returns table (id uuid, full_name text, role text, enabled boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(array['admin']) or not public.mfa_ok() then raise exception 'NOT_ALLOWED'; end if;
  return query select p.id, coalesce(p.full_name, p.email), p.role::text, public.mfa_enrolled(p.id)
    from profiles p where p.active and p.role::text in ('admin', 'general_manager') order by p.role::text, 2;
end $$;

-- ---- تستخدمها دالة costing-session فقط (بعد التحقق من الرمز السري) ----
create or replace function public.mfa_mark_grg(p_session uuid, p_user uuid)
returns void language sql volatile security definer set search_path = public as $$
  delete from mfa_sessions m where m.user_id = p_user and m.created_at < now() - interval '1 day'
     and not exists (select 1 from auth.sessions s where s.id = m.session_id);
  insert into mfa_sessions (session_id, user_id, kind) values (p_session, p_user, 'grg') on conflict do nothing;
$$;

revoke all on function public.mfa_enrolled(uuid), public.mfa_pass(text[]), public.mfa_hash(uuid, text), public.mfa_new_codes(),
  public.mfa_use_code(text), public.mfa_reset(uuid), public.mfa_people(), public.mfa_mark_grg(uuid, uuid), public.mfa_status(),
  public.mfa_ok(), public.mfa_gate() from public, anon, authenticated;
grant execute on function public.mfa_new_codes(), public.mfa_use_code(text), public.mfa_reset(uuid), public.mfa_people(),
  public.mfa_status(), public.mfa_ok() to authenticated;
grant execute on function public.mfa_gate() to anon, authenticated, service_role;
grant execute on function public.mfa_mark_grg(uuid, uuid) to service_role;

-- GRG screens that are open right now go on until their access token ends
insert into public.mfa_sessions (session_id, user_id, kind)
select s.id, s.user_id, 'grg' from auth.sessions s
 where not public.mfa_enrolled(s.user_id)
   and exists (select 1 from auth.mfa_amr_claims a where a.session_id = s.id and a.authentication_method = 'otp')
on conflict do nothing;

-- ---- الملفات (صور الفواتير) والتنبيهات الفورية لا تمر على البوابة: قاعدة مقيّدة لكل واحد ----
drop policy if exists mfa_required on storage.objects;
create policy mfa_required on storage.objects as restrictive for all to authenticated
  using ((select public.mfa_ok())) with check ((select public.mfa_ok()));
drop policy if exists mfa_required on public.notifications;
create policy mfa_required on public.notifications as restrictive for all to authenticated
  using (public.mfa_ok()) with check (public.mfa_ok());

-- ---- تشغيل البوابة ----
alter role authenticator set pgrst.db_pre_request = 'public.mfa_gate';
notify pgrst, 'reload config';
notify pgrst, 'reload schema';

-- =====================================================================
--  الطوارئ (من محرر SQL في لوحة Supabase):
--  ضاع جوال مدير النظام وضاعت رموز الاسترجاع معاً:
--    delete from auth.mfa_factors where user_id = (select id from public.profiles where email = 'البريد');
--  إيقاف البوابة كلها:
--    alter role authenticator reset pgrst.db_pre_request; notify pgrst, 'reload config';
-- =====================================================================
