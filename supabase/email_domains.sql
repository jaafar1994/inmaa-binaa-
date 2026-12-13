-- =====================================================================
--  النطاقات المسموحة للبريد: لا يُسمح بإنشاء حساب إلا ببريد من نطاق مسموح
--  (يُطبَّق داخل قاعدة البيانات على auth.users، والمدير يضيف النطاقات من صفحة المستخدمين)
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.allowed_domains (
  domain      text primary key check (domain ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'),
  created_at  timestamptz not null default now(),
  created_by  uuid references auth.users(id) on delete set null default auth.uid()
);
insert into public.allowed_domains (domain, created_by) values ('grc2000.com', null), ('algazykw.com', null)
on conflict (domain) do nothing;

alter table public.allowed_domains enable row level security;
drop policy if exists allowed_domains_read on public.allowed_domains;
create policy allowed_domains_read on public.allowed_domains for select to authenticated using (true);
drop policy if exists allowed_domains_insert on public.allowed_domains;
create policy allowed_domains_insert on public.allowed_domains for insert to authenticated with check (public.my_role() = 'admin');
drop policy if exists allowed_domains_delete on public.allowed_domains;
create policy allowed_domains_delete on public.allowed_domains for delete to authenticated using (public.my_role() = 'admin');
revoke all on public.allowed_domains from anon;
grant select, insert, delete on public.allowed_domains to authenticated;

-- سؤال قبل التسجيل (لرسالة واضحة في شاشة التسجيل): يرجع نعم/لا فقط
create or replace function public.email_domain_allowed(p_email text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from allowed_domains where domain = lower(split_part(trim(p_email), '@', 2)))
$$;
revoke execute on function public.email_domain_allowed(text) from public;
grant execute on function public.email_domain_allowed(text) to anon, authenticated;

-- المنع الفعلي: أي حساب جديد (أو تغيير بريد) بنطاق غير مسموح يُرفض
create or replace function public.check_email_domain()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.email is not null and not exists (
    select 1 from allowed_domains where domain = lower(split_part(new.email, '@', 2))) then
    raise exception 'EMAIL_DOMAIN_NOT_ALLOWED';
  end if;
  return new;
end $$;
revoke execute on function public.check_email_domain() from authenticated, anon, public;

drop trigger if exists check_email_domain_ins on auth.users;
create trigger check_email_domain_ins
  before insert on auth.users
  for each row execute function public.check_email_domain();
drop trigger if exists check_email_domain_upd on auth.users;
create trigger check_email_domain_upd
  before update of email on auth.users
  for each row when (new.email is distinct from old.email)
  execute function public.check_email_domain();
