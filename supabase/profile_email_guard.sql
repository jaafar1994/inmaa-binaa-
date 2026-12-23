-- =====================================================================
--  إيميل المستخدم في profiles = إيميل تسجيل الدخول دائماً
--  - لا أحد يقدر يغيّر profiles.email من الموقع أو الـ API (ولا المدير).
--  - إذا تغيّر إيميل تسجيل الدخول (auth.users) يتحدّث profiles.email تلقائياً.
--  - لا يتكرر نفس الإيميل في حسابين.
--  السبب: نظام التكاليف يتعرّف على الشخص بالإيميل (costing_as)، فلو أحد غيّر إيميله
--  لإيميل شخص ثاني ممكن يُفتح حسابه بدل حساب الشخص الصحيح.
-- =====================================================================

create or replace function public.guard_profile_email() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.email is distinct from old.email
     and coalesce(current_setting('app.profile_email_sync', true), '') <> 'on' then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
revoke all on function public.guard_profile_email() from public, anon, authenticated;

drop trigger if exists trg_guard_profile_email on public.profiles;
create trigger trg_guard_profile_email before update of email on public.profiles
  for each row execute function public.guard_profile_email();

create or replace function public.sync_profile_email() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform set_config('app.profile_email_sync', 'on', true);
  update public.profiles set email = new.email where id = new.id and email is distinct from new.email;
  perform set_config('app.profile_email_sync', 'off', true);
  return new;
end $$;
revoke all on function public.sync_profile_email() from public, anon, authenticated;

drop trigger if exists on_auth_user_email_changed on auth.users;
create trigger on_auth_user_email_changed after update of email on auth.users
  for each row when (new.email is distinct from old.email) execute function public.sync_profile_email();

create unique index if not exists profiles_email_unique on public.profiles (lower(email));
