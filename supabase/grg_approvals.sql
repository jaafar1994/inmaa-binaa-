-- =====================================================================
--  اعتماد موظفي دليل GRG قبل أن يسجّلوا (grg_approvals)
--  المدير يعتمد الموظف من صفحة المستخدمين: بصلاحيات يختارها، أو بدون صلاحيات.
--  عند تسجيل الموظف بنفس البريد يأخذ حسابه الدور والصلاحيات المعتمدة تلقائياً،
--  ويُسمح له بالتسجيل حتى لو كان نطاق بريده غير موجود في النطاقات المسموحة.
--  لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.
-- =====================================================================

create table if not exists public.grg_approvals (
  email        text primary key check (email = lower(trim(email)) and email like '%@%'),
  full_name    text,
  whatsapp     text,
  role         app_role not null default 'viewer',
  perms        jsonb not null default '{}'::jsonb,
  building_ids bigint[] not null default '{}'::bigint[],
  approved_by  uuid default auth.uid(),
  approved_at  timestamptz not null default now(),
  used_at      timestamptz
);

alter table public.grg_approvals enable row level security;

drop policy if exists grg_approvals_admin on public.grg_approvals;
create policy grg_approvals_admin on public.grg_approvals
  for all using (my_role() = 'admin'::app_role) with check (my_role() = 'admin'::app_role);

grant select, insert, update, delete on public.grg_approvals to authenticated;
-- edge functions grg-activate / grg-login read this table with the service role
grant select, insert, update, delete on public.grg_approvals to service_role;
grant select on public.profiles to service_role;

-- approved e-mails may sign up even when their domain is not in allowed_domains
create or replace function public.email_domain_allowed(p_email text)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (select 1 from allowed_domains where domain = lower(split_part(trim(p_email), '@', 2)))
      or exists (select 1 from grg_approvals where email = lower(trim(p_email)));
$$;

create or replace function public.check_email_domain()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.email is not null
     and not exists (select 1 from allowed_domains where domain = lower(split_part(new.email, '@', 2)))
     and not exists (select 1 from grg_approvals where email = lower(trim(new.email))) then
    raise exception 'EMAIL_DOMAIN_NOT_ALLOWED';
  end if;
  return new;
end $$;

-- new account: take the approved role / permissions when the e-mail was approved
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.grg_approvals;
begin
  select * into a from public.grg_approvals where email = lower(trim(new.email));
  insert into public.profiles (id, email, full_name, role, perms, building_ids, whatsapp)
  values (
    new.id,
    new.email,
    coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), a.full_name, split_part(new.email, '@', 1)),
    case when not exists (select 1 from public.profiles) then 'admin'::app_role
         when a.email is not null then a.role
         else 'viewer'::app_role end,
    coalesce(a.perms, '{}'::jsonb),
    coalesce(a.building_ids, '{}'::bigint[]),
    a.whatsapp
  );
  if a.email is not null then
    update public.grg_approvals set used_at = now() where email = a.email;
  end if;
  return new;
end $$;
