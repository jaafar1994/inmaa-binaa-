-- =====================================================================
--  آخر ظهور للمستخدمين (يُحدَّث من الموقع كل دقيقة أثناء الاستخدام)
-- =====================================================================
alter table public.profiles add column if not exists last_seen_at timestamptz;

create or replace function public.touch_presence()
returns void language sql security definer set search_path = public as $$
  update profiles set last_seen_at = now() where id = auth.uid() and active
$$;
revoke execute on function public.touch_presence() from anon, public;
grant execute on function public.touch_presence() to authenticated;
