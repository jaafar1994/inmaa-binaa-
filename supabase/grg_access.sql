-- =====================================================================
--  دليل GRG: من له دخول عندنا (account_requested) — يُضاف إلى نهاية schema.sql
--  • من صار account_requested = false أو انتهت خدمته في الدليل: يُوقف دخوله (active = false)
--    ويُعلَّم grg_suspended حتى يعود دخوله تلقائياً إذا فعّله مالك GRG من جديد.
--  • يُحفظ رقم الموبايل القادم من الدليل في profiles.mobile (الدخول من تطبيق GRG يطابق به).
--  • مدير النظام لا يُوقف أبداً. الاستثناءات الأخرى في app_settings('grg_access').
--  • تُشغَّل كل 5 دقائق من الخادم (pg_cron → دالة grg-sync)، ومن صفحة المستخدمين.
--  لا يحذف أي بيانات.
-- =====================================================================
alter table public.profiles add column if not exists grg_suspended boolean not null default false;

-- the GRG sync (service role, flag on for this transaction only) may change active
create or replace function public.guard_profile_role()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.role is distinct from old.role or new.active is distinct from old.active or new.perms is distinct from old.perms
      or new.building_ids is distinct from old.building_ids)
     and not has_role(array['admin']::text[])
     and not (coalesce(current_setting('app.grg_sync', true), '') = 'on'
              and new.role is not distinct from old.role and new.perms is not distinct from old.perms
              and new.building_ids is not distinct from old.building_ids) then
    raise exception 'NOT_ALLOWED';
  end if;
  if old.id = auth.uid() and (new.role <> 'admin' or not new.active) and old.role = 'admin'
     and not exists (select 1 from profiles where role = 'admin' and active and id <> old.id) then
    raise exception 'LAST_ADMIN';
  end if;
  return new;
end $$;

insert into public.app_settings (key, value)
values ('grg_access', '{"enforce": true, "exempt_roles": ["admin", "general_manager"], "suspend_missing": false}'::jsonb)
on conflict (key) do nothing;

-- p_emps: the whole directory list as GRG sends it
create or replace function public.grg_apply_access(p_emps jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  cfg jsonb := coalesce((select value from public.app_settings where key = 'grg_access'), '{}'::jsonb);
  exempt text[] := array(select jsonb_array_elements_text(coalesce(cfg -> 'exempt_roles', '[]'::jsonb))) || array['admin'];
  p record; e jsonb; n int; ok boolean;
  stopped jsonb := '[]'; restored jsonb := '[]'; mobiles int := 0;
begin
  if p_emps is null or jsonb_array_length(p_emps) = 0 then return jsonb_build_object('skipped', true); end if;
  perform set_config('app.grg_sync', 'on', true);
  for p in select * from public.profiles loop
    e := null;
    select x into e from jsonb_array_elements(p_emps) x
     where nullif(trim(x ->> 'email'), '') is not null and lower(trim(x ->> 'email')) = lower(p.email) limit 1;
    if e is null and public.costing_mobile(coalesce(p.mobile, p.whatsapp)) is not null then
      select count(*) into n from jsonb_array_elements(p_emps) x
       where public.costing_mobile(x ->> 'mobile') = public.costing_mobile(coalesce(p.mobile, p.whatsapp));
      if n = 1 then
        select x into e from jsonb_array_elements(p_emps) x
         where public.costing_mobile(x ->> 'mobile') = public.costing_mobile(coalesce(p.mobile, p.whatsapp));
      end if;
    end if;
    -- keep the directory's mobile (login from the GRG app matches by it)
    if e is not null and public.costing_mobile(e ->> 'mobile') is not null and p.mobile is distinct from (e ->> 'mobile') then
      update public.profiles set mobile = e ->> 'mobile' where id = p.id;
      mobiles := mobiles + 1;
    end if;
    if not coalesce((cfg ->> 'enforce')::boolean, false) or p.role::text = any (exempt) then continue; end if;
    if e is null and not coalesce((cfg ->> 'suspend_missing')::boolean, false) then continue; end if;
    ok := e is not null and coalesce((e ->> 'account_requested')::boolean, false)
          and coalesce(e ->> 'status', 'active') <> 'terminated' and nullif(e ->> 'end_date', '') is null;
    if not ok and p.active then
      update public.profiles set active = false, grg_suspended = true where id = p.id;
      stopped := stopped || to_jsonb(p.email);
    elsif ok and not p.active and p.grg_suspended then
      update public.profiles set active = true, grg_suspended = false where id = p.id;
      restored := restored || to_jsonb(p.email);
    end if;
  end loop;
  return jsonb_build_object('stopped', stopped, 'restored', restored, 'mobiles', mobiles);
end $$;
revoke all on function public.grg_apply_access(jsonb) from public, anon, authenticated;
grant execute on function public.grg_apply_access(jsonb) to service_role;

-- secret the 5-minute job sends to the grg-sync function
do $$ begin
  if not exists (select 1 from vault.secrets where name = 'grg_sync_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'grg_sync_secret');
  end if;
end $$;
create or replace function public.grg_sync_secret()
returns text language sql security definer set search_path = public as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'grg_sync_secret'
$$;
revoke all on function public.grg_sync_secret() from public, anon, authenticated;
grant execute on function public.grg_sync_secret() to service_role;

select cron.unschedule('grg-sync') where exists (select 1 from cron.job where jobname = 'grg-sync');
select cron.schedule('grg-sync', '*/5 * * * *', $c$
  select net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/grg-sync',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-grg-sync', public.grg_sync_secret()),
    body := '{}'::jsonb)
$c$);
