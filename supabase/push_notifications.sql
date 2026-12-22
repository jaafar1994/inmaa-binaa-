-- =====================================================================
--  تنبيه يصل والموقع مغلق (Web Push) + تذكير تلقائي بالطلب المتأخر
--
--  ١) التنبيه: كل صف يُضاف إلى notifications (بأي طريقة: notify_users / notify_roles / notify_perm)
--     يُرسل تلقائياً إلى أجهزة صاحبه عبر دالة الخادم push-send. لا يلزم أي ربط لتنبيه جديد.
--  ٢) التذكير: كل 15 دقيقة وقت الدوام، من تأخر عنده طلب شراء أو صيانة يصله تذكير.
--     المدد بساعات الدوام، فلا يُحسب الليل ولا العطلة. الإعدادات في app_settings 'approval_reminders'.
--
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

-- ---------- أجهزة الموظفين ----------
create table if not exists public.push_subscriptions (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  endpoint   text not null unique,
  p256dh     text not null,
  auth       text not null,
  lang       text not null default 'ar',
  created_at timestamptz not null default now(),
  last_ok_at timestamptz,
  last_error text
);
create index if not exists push_subscriptions_user_idx on public.push_subscriptions(user_id);
-- لا وصول مباشر من الموقع: التسجيل عبر push_subscribe فقط
alter table public.push_subscriptions enable row level security;
revoke all on public.push_subscriptions from anon, authenticated;
grant select, update, delete on public.push_subscriptions to service_role;

-- ---------- المفاتيح (في vault) ----------
do $$ begin
  if not exists (select 1 from vault.secrets where name = 'push_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'push_secret');
  end if;
end $$;
create or replace function public.push_secret()
returns text language sql security definer set search_path = public as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'push_secret'
$$;
create or replace function public.push_vapid()
returns jsonb language sql security definer set search_path = public as $$
  select decrypted_secret::jsonb from vault.decrypted_secrets where name = 'push_vapid'
$$;
-- تُولَّد المفاتيح داخل دالة الخادم أول مرة وتُحفظ هنا، ولا تُستبدل بعدها
create or replace function public.push_vapid_init(p_keys jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform pg_advisory_xact_lock(hashtext('push_vapid'));
  if not exists (select 1 from vault.secrets where name = 'push_vapid') then
    perform vault.create_secret(p_keys::text, 'push_vapid');
  end if;
  return public.push_vapid();
end $$;
revoke all on function public.push_secret() from public, anon, authenticated;
revoke all on function public.push_vapid() from public, anon, authenticated;
revoke all on function public.push_vapid_init(jsonb) from public, anon, authenticated;
grant execute on function public.push_secret() to service_role;
grant execute on function public.push_vapid() to service_role;
grant execute on function public.push_vapid_init(jsonb) to service_role;

-- المفتاح العام فقط، يحتاجه المتصفح للتسجيل
create or replace function public.push_public_key()
returns text language sql security definer set search_path = public as $$
  select public.push_vapid() ->> 'publicKey'
$$;
revoke all on function public.push_public_key() from public, anon;
grant execute on function public.push_public_key() to authenticated;

create or replace function public.push_post(p_body jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/push-send',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', public.push_secret()),
    body := p_body,
    timeout_milliseconds := 30000);
end $$;
revoke all on function public.push_post(jsonb) from public, anon, authenticated;

-- ---------- تسجيل جهاز المستخدم الحالي ----------
create or replace function public.push_subscribe(p_endpoint text, p_p256dh text, p_auth text, p_lang text default 'ar', p_test boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare sid bigint;
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  -- خدمات التنبيه المعروفة فقط، حتى لا يُستخدم الخادم للاتصال بعناوين أخرى
  if length(p_endpoint) > 2000 or length(p_p256dh) > 200 or length(p_auth) > 100
     or p_endpoint !~ '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*push\.services\.mozilla\.com|([a-z0-9-]+\.)*notify\.windows\.com)/' then
    raise exception 'NOT_ALLOWED';
  end if;
  insert into push_subscriptions (user_id, endpoint, p256dh, auth, lang)
  values (auth.uid(), p_endpoint, p_p256dh, p_auth, case when p_lang = 'en' then 'en' else 'ar' end)
  on conflict (endpoint) do update
    set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth, lang = excluded.lang
  returning id into sid;
  if p_test then perform push_post(jsonb_build_object('test', sid)); end if;
end $$;
revoke all on function public.push_subscribe(text, text, text, text, boolean) from public, anon;
grant execute on function public.push_subscribe(text, text, text, text, boolean) to authenticated;

-- ---------- ما ترسله دالة الخادم ----------
create or replace function public.push_batch(p_ids bigint[])
returns table (sub_id bigint, endpoint text, p256dh text, auth text, lang text,
               notif_id bigint, title_ar text, title_en text, body text, link text)
language sql security definer set search_path = public as $$
  select s.id, s.endpoint, s.p256dh, s.auth, s.lang, n.id, n.title_ar, n.title_en, n.body, n.link
    from notifications n
    join profiles p on p.id = n.user_id and p.active
    join push_subscriptions s on s.user_id = n.user_id
   where n.id = any(p_ids) and n.read_at is null
$$;
revoke all on function public.push_batch(bigint[]) from public, anon, authenticated;
grant execute on function public.push_batch(bigint[]) to service_role;

-- ---------- كل تنبيه جديد يُرسل للأجهزة ----------
create or replace function public.notifications_push()
returns trigger language plpgsql security definer set search_path = public as $$
declare ids bigint[];
begin
  select array_agg(n.id) into ids from new_rows n
   where exists (select 1 from push_subscriptions s where s.user_id = n.user_id);
  if ids is not null then perform push_post(jsonb_build_object('ids', to_jsonb(ids))); end if;
  return null;
exception when others then
  raise warning 'notifications_push: %', sqlerrm;  -- تعذّر الإرسال لا يوقف الموافقة نفسها
  return null;
end $$;
revoke all on function public.notifications_push() from public, anon, authenticated;
drop trigger if exists trg_notifications_push on public.notifications;
create trigger trg_notifications_push after insert on public.notifications
  referencing new table as new_rows for each statement execute function public.notifications_push();

-- =====================================================================
--  وقت الدوام (بتوقيت الكويت)
--  weekend: أيام العطلة (1 = الاثنين … 5 = الجمعة، 6 = السبت، 7 = الأحد). holidays: تواريخ العطل الرسمية.
--  first_after_hours: أول تذكير بعد كم ساعة دوام. repeat_hours: ثم كل كم ساعة دوام.
-- =====================================================================
insert into public.app_settings (key, value) values ('approval_reminders',
  '{"enabled": true, "start": "08:00", "end": "17:00", "weekend": [5], "holidays": [], "first_after_hours": 4, "repeat_hours": 9}')
on conflict (key) do nothing;

-- دقائق الدوام بين وقتين
create or replace function public.work_minutes(p_from timestamptz, p_to timestamptz)
returns integer language sql stable security definer set search_path = public as $$
  with cfg as (select value v from app_settings where key = 'approval_reminders'),
  span as (select p_from at time zone 'Asia/Kuwait' a, p_to at time zone 'Asia/Kuwait' b),
  days as (
    select d::date as d from span, cfg, generate_series(span.a::date, span.b::date, interval '1 day') d
     where not (v -> 'weekend') @> to_jsonb(extract(isodow from d)::int)
       and not (v -> 'holidays') @> to_jsonb(to_char(d, 'YYYY-MM-DD')))
  select coalesce(floor(sum(greatest(extract(epoch from
           least(b, d + (v ->> 'end')::time) - greatest(a, d + (v ->> 'start')::time)), 0)) / 60), 0)::int
    from days, span, cfg
$$;

create or replace function public.in_work_hours(p_at timestamptz default now())
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select not (v -> 'weekend') @> to_jsonb(extract(isodow from k)::int)
                      and not (v -> 'holidays') @> to_jsonb(to_char(k, 'YYYY-MM-DD'))
                      and k::time >= (v ->> 'start')::time and k::time < (v ->> 'end')::time
                     from (select value v, p_at at time zone 'Asia/Kuwait' k from app_settings where key = 'approval_reminders') x), false)
$$;
revoke all on function public.work_minutes(timestamptz, timestamptz) from public, anon, authenticated;
revoke all on function public.in_work_hours(timestamptz) from public, anon, authenticated;

-- =====================================================================
--  من ينتظره الطلب الآن ومنذ متى (يستخدمها التذكير اليدوي والتلقائي)
-- =====================================================================
create or replace function public.pr_waiting(p_id bigint, p_exclude uuid default null)
returns table (number text, title_ar text, title_en text, link text, since timestamptz, targets uuid[])
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare r record; maint boolean; pkey text; prole text; step_ar text; step_en text;
begin
  select * into r from purchase_requests p where p.id = p_id;
  if not found then return; end if;
  maint := r.request_type is not distinct from 'maintenance';
  case r.status::text
    when 'submitted' then pkey := 'mprice'; prole := 'purchasing';
      step_ar := 'بانتظار التسعير'; step_en := 'request waiting for pricing';
    when 'returned' then pkey := 'mprice'; prole := 'purchasing';
      step_ar := 'مُعاد بانتظار التعديل'; step_en := 'returned request waiting for changes';
    when 'priced' then pkey := 'mprop'; prole := 'general_manager';
      step_ar := case when maint then 'بانتظار موافقة مسؤول قسم العقار' else 'بانتظار موافقتك' end;
      step_en := case when maint then 'request awaiting property department manager' else 'request awaiting your approval' end;
    when 'prop_approved' then
      if not maint then return; end if;
      pkey := 'mgm'; step_ar := 'بانتظار موافقتك'; step_en := 'request awaiting your approval';
    when 'gm_approved' then pkey := 'mfinance'; prole := 'finance';
      step_ar := 'بانتظار موافقة المالية'; step_en := 'request awaiting finance approval';
    when 'fin_approved' then pkey := 'mprice'; prole := 'purchasing';
      step_ar := 'بانتظار الاعتماد النهائي'; step_en := 'request awaiting final approval';
    else return;
  end case;

  number := r.number;
  title_ar := 'تذكير: ' || case when maint then 'طلب صيانة ' else 'طلب شراء ' end || step_ar;
  title_en := 'Reminder: ' || case when maint then 'maintenance ' else 'purchase ' end || step_en;
  link := case when maint then '#/mrequests/' else '#/requests/' end || p_id;
  select max(e.created_at) into since from purchase_request_events e
   where e.request_id = p_id and e.action not in ('remind', 'admin_edit');
  since := coalesce(since, r.created_at);

  select array_agg(p.id) into targets from profiles p
   where p.active and p.id is distinct from p_exclude
     and case when maint then p.role::text <> 'admin' and public.user_perm(p.id, pkey) else p.role::text = prole end;
  if targets is null then
    select array_agg(p.id) into targets from profiles p
     where p.active and p.role::text = 'admin' and p.id is distinct from p_exclude;
  end if;
  return next;
end $$;
revoke all on function public.pr_waiting(bigint, uuid) from public, anon, authenticated;

-- ---------- التذكير اليدوي: نفس السلوك السابق ----------
create or replace function public.pr_remind(p_id bigint, p_note text default null)
returns integer language plpgsql security definer set search_path = public as $$
declare
  r record; w record; days int; wait_txt text; me text; note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  -- نفس شرط رؤية الطلب
  if not (can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;
  select * into w from pr_waiting(p_id, auth.uid());
  if not found then raise exception 'INVALID_STATUS'; end if;

  -- مرة واحدة كل ساعة لنفس الطلب
  if exists (select 1 from purchase_request_events
              where request_id = p_id and action = 'remind' and created_at > now() - interval '1 hour') then
    raise exception 'REMIND_TOO_SOON';
  end if;
  if w.targets is null then return 0; end if;

  days := floor(extract(epoch from now() - w.since) / 86400);
  wait_txt := 'ينتظر منذ ' || case when days < 1 then 'اليوم' when days = 1 then 'يوم' when days = 2 then 'يومين'
                                     when days <= 10 then days || ' أيام' else days || ' يوماً' end;
  select coalesce(full_name, '') into me from profiles where id = auth.uid();
  perform notify_users(w.targets, 'pr_remind', w.title_ar, w.title_en,
    w.number || ' — ' || wait_txt || ' — من ' || me || coalesce(' — ' || note, ''), w.link);

  -- يُسجَّل في سجل الموافقات (لا يغيّر الحالة)
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'remind', null, null, note);
  return coalesce(array_length(w.targets, 1), 0);
end $$;
revoke execute on function public.pr_remind(bigint, text) from anon, public;
grant execute on function public.pr_remind(bigint, text) to authenticated;

-- ---------- التذكير التلقائي ----------
create table if not exists public.pr_auto_reminders (
  request_id bigint primary key references public.purchase_requests(id) on delete cascade,
  last_at    timestamptz not null
);
alter table public.pr_auto_reminders enable row level security;
revoke all on public.pr_auto_reminders from anon, authenticated;

create or replace function public.pr_remind_auto(p_now timestamptz default now())
returns integer language plpgsql security definer set search_path = public as $$
declare cfg jsonb; pr record; w record; last_rem timestamptz; days int; sent int := 0;
begin
  select value into cfg from app_settings where key = 'approval_reminders';
  if not coalesce((cfg ->> 'enabled')::boolean, false) or not in_work_hours(p_now) then return 0; end if;
  for pr in select id from purchase_requests
             where status::text in ('submitted', 'returned', 'priced', 'prop_approved', 'gm_approved', 'fin_approved') loop
    begin
      select * into w from pr_waiting(pr.id);
      if not found or w.targets is null then continue; end if;
      -- آخر تذكير في هذه المرحلة، يدوياً كان أو تلقائياً
      select max(at) into last_rem from (
        select last_at as at from pr_auto_reminders where request_id = pr.id
        union all
        select created_at from purchase_request_events where request_id = pr.id and action = 'remind') x
       where at > w.since;
      if work_minutes(coalesce(last_rem, w.since), p_now)
           < 60 * (cfg ->> case when last_rem is null then 'first_after_hours' else 'repeat_hours' end)::numeric then
        continue;
      end if;
      days := (p_now at time zone 'Asia/Kuwait')::date - (w.since at time zone 'Asia/Kuwait')::date;
      perform notify_users(w.targets, 'pr_remind', w.title_ar, w.title_en,
        w.number || ' — ينتظر منذ ' || case when days < 1 then 'اليوم' when days = 1 then 'أمس' when days = 2 then 'يومين'
          when days <= 10 then days || ' أيام' else days || ' يوماً' end || ' — تذكير تلقائي', w.link);
      insert into pr_auto_reminders (request_id, last_at) values (pr.id, date_trunc('minute', p_now))
        on conflict (request_id) do update set last_at = excluded.last_at;
      sent := sent + 1;
    exception when others then
      raise warning 'pr_remind_auto %: %', pr.id, sqlerrm;  -- طلب واحد لا يوقف الباقي
    end;
  end loop;
  return sent;
end $$;
revoke all on function public.pr_remind_auto(timestamptz) from public, anon, authenticated;

select cron.unschedule('pr-remind-auto') where exists (select 1 from cron.job where jobname = 'pr-remind-auto');
select cron.schedule('pr-remind-auto', '*/15 * * * *', 'select public.pr_remind_auto()');
