-- =====================================================================
--  نائب وقت الغياب
--  مدير النظام يختار من ينوب عن صاحب مرحلة موافقة، من تاريخ إلى تاريخ (بتوقيت الكويت).
--  • النائب يأخذ المراحل المختارة وحدها خلال المدة، ولا يُكتب شيء في صلاحياته: بعد آخر يوم ترجع وحدها.
--  • إشعارات المرحلة وتذكيراتها تصل النائب بدل الغائب. والغائب يبقى قادراً على الموافقة إذا دخل بنفسه.
--  • إذا أُوقف حساب الغائب أو سُحبت منه المرحلة تتوقف النيابة عنها.
--  • من لا يعمل على المقاولات (أو الصيانة) لا تنتقل إليه مراحلها إلا بتأكيد صريح من مدير النظام (p_cross).
--  • سجل الموافقات يحفظ «نيابة عن». لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

create table if not exists public.deputies (
  id bigint generated always as identity primary key,
  principal_id uuid not null references public.profiles(id) on delete cascade,
  deputy_id uuid not null references public.profiles(id) on delete cascade,
  keys text[] not null,
  from_date date not null,
  to_date date not null,
  created_by uuid,
  created_at timestamptz not null default now(),
  ended_at timestamptz,
  check (principal_id <> deputy_id),
  check (to_date >= from_date),
  check (cardinality(keys) > 0 and keys <@ array['price', 'gm', 'finance', 'price_final', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final'])
);
create index if not exists deputies_deputy_idx on public.deputies (deputy_id) where ended_at is null;
create index if not exists deputies_principal_idx on public.deputies (principal_id) where ended_at is null;
-- القراءة والكتابة من الدوال فقط
alter table public.deputies enable row level security;
revoke all on public.deputies from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'backup_reader') then grant select on public.deputies to backup_reader; end if;
end $$;

create or replace function public.kw_today() returns date language sql stable set search_path = public as $$
  select (now() at time zone 'Asia/Kuwait')::date
$$;

-- المراحل السارية اليوم: صف لكل مرحلة ما زال الغائب يملكها بنفسه، وحسابه وحساب النائب مفعّلان
create or replace function public.deputy_steps_now()
returns table (principal_id uuid, deputy_id uuid, step text) language sql stable security definer set search_path = public as $$
  select d.principal_id, d.deputy_id, k
    from deputies d
    join profiles p on p.id = d.principal_id and p.active
    join profiles s on s.id = d.deputy_id and s.active
    cross join lateral unnest(d.keys) k
   where d.ended_at is null and kw_today() between d.from_date and d.to_date
     and perm_eff(p.role::text, p.perms, k)
$$;
revoke all on function public.deputy_steps_now() from public, anon, authenticated;

-- عمّن ينوب هذا الحساب الآن في هذه المرحلة (ورؤية الطلبات تأتي مع مرحلتها)
create or replace function public.deputy_for(p_uid uuid, p_key text)
returns uuid language sql stable security definer set search_path = public as $$
  select principal_id from deputy_steps_now()
   where deputy_id = p_uid
     and (step = p_key or p_key = case when step like 'm%' then 'see_all_mpr' else 'see_all_pr' end)
   limit 1
$$;
revoke all on function public.deputy_for(uuid, text) from public, anon, authenticated;

-- صاحب المرحلة غائب الآن وله نائب فيها
create or replace function public.step_away(p_uid uuid, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from deputy_steps_now() where principal_id = p_uid and step = p_key)
$$;
revoke all on function public.step_away(uuid, text) from public, anon, authenticated;

-- كل الصلاحيات تمر من هاتين الدالتين: صلاحية الحساب نفسه، أو نيابته الآن
create or replace function public.user_perm(p_uid uuid, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select case when perm_eff(p.role::text, p.perms, p_key) then true else deputy_for(p.id, p_key) is not null end
                     from profiles p where p.id = p_uid and p.active), false)
$$;
create or replace function public.has_perm(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select user_perm(auth.uid(), p_key)
$$;

-- الإشعارات والتذكيرات: للنائب بدل الغائب (ولو كان النائب مدير النظام)
select pg_temp.swap('public.notify_perm(text,uuid,text,text,text,text,text)',
  $a$where active and role::text <> 'admin' and public.user_perm(id, p_key) and id is distinct from p_exclude;$a$,
  $a$where active and (role::text <> 'admin' or deputy_for(id, p_key) is not null) and public.user_perm(id, p_key)
     and not step_away(id, p_key) and id is distinct from p_exclude;$a$);
select pg_temp.swap('public.pr_waiting(bigint,uuid)',
  $a$     and p.role::text <> 'admin' and public.user_perm(p.id, case when maint then pkey else prole end);$a$,
  $a$     and (p.role::text <> 'admin' or deputy_for(p.id, case when maint then pkey else prole end) is not null)
     and public.user_perm(p.id, case when maint then pkey else prole end) and not step_away(p.id, case when maint then pkey else prole end);$a$);

-- سجل الموافقات: من وافق نيابةً، وعن من (الاسم محفوظ كما كان وقتها)
alter table public.purchase_request_events add column if not exists on_behalf_of uuid;
alter table public.purchase_request_events add column if not exists on_behalf_name text;
create or replace function public.pr_event_deputy()
returns trigger language plpgsql security definer set search_path = public as $$
declare k text; me record; boss uuid;
begin
  new.on_behalf_of := null; new.on_behalf_name := null;
  k := case when new.action = 'price' then 'price' when new.action like 'prop\_%' then 'mprop' when new.action like 'gm\_%' then 'gm'
            when new.action like 'fin\_%' then 'finance' when new.action = 'final_approve' then 'price_final' end;
  if k is null then return new; end if;
  select pr_key(r.request_type, k) into k from purchase_requests r where r.id = new.request_id;
  select role::text as role, perms into me from profiles where id = new.user_id;
  if not found or (me.role <> 'admin' and perm_eff(me.role, me.perms, k)) then return new; end if;
  boss := deputy_for(new.user_id, k);
  if boss is not null then
    new.on_behalf_of := boss;
    select coalesce(nullif(full_name, ''), email) into new.on_behalf_name from profiles where id = boss;
  end if;
  return new;
end $$;
revoke all on function public.pr_event_deputy() from public, anon, authenticated;
drop trigger if exists trg_pr_event_deputy on public.purchase_request_events;
create trigger trg_pr_event_deputy before insert on public.purchase_request_events for each row execute function public.pr_event_deputy();

-- القائمة: مدير النظام يرى الكل، وغيره ما يخصه. steps = ما يعمل فعلاً الآن أو عند بدء المدة
create or replace function public.deputies_list()
returns table (id bigint, principal_id uuid, principal_name text, deputy_id uuid, deputy_name text, steps text[], from_date date, to_date date)
language sql stable security definer set search_path = public as $$
  select d.id, d.principal_id, coalesce(nullif(p.full_name, ''), p.email), d.deputy_id, coalesce(nullif(s.full_name, ''), s.email),
         array(select k from unnest(d.keys) k where p.active and s.active and perm_eff(p.role::text, p.perms, k)), d.from_date, d.to_date
    from deputies d join profiles p on p.id = d.principal_id join profiles s on s.id = d.deputy_id
   where d.ended_at is null and d.to_date >= kw_today()
     and my_role() is not null and (my_role() = 'admin' or auth.uid() in (d.principal_id, d.deputy_id))
   order by d.from_date, d.id
$$;
revoke all on function public.deputies_list() from public, anon;
grant execute on function public.deputies_list() to authenticated;

create or replace function public.deputy_note(p_id bigint, p_end boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d record; span text; uname text; info jsonb;
begin
  select x.*, coalesce(nullif(p.full_name, ''), p.email) pname, coalesce(nullif(s.full_name, ''), s.email) dname into d
    from deputies x join profiles p on p.id = x.principal_id join profiles s on s.id = x.deputy_id where x.id = p_id;
  span := 'من ' || to_char(d.from_date, 'YYYY/MM/DD') || ' إلى ' || to_char(d.to_date, 'YYYY/MM/DD');
  if d.deputy_id is distinct from auth.uid() then
    perform notify_users(array[d.deputy_id], 'deputy',
      case when p_end then 'انتهت نيابتك عن ' else 'أنت نائب عن ' end || d.pname,
      case when p_end then 'You no longer stand in for ' else 'You stand in for ' end || d.pname, span, '#/mytasks');
  end if;
  if d.principal_id is distinct from auth.uid() then
    perform notify_users(array[d.principal_id], 'deputy',
      case when p_end then 'رجعت إليك مراحلك من ' else 'ينوب عنك وقت غيابك ' end || d.dname,
      case when p_end then 'Your steps are back from ' else 'Standing in for you: ' end || d.dname, span, '#/mytasks');
  end if;
  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();
  info := jsonb_build_object('deputy', d.dname, 'principal', d.pname, 'from_date', d.from_date, 'to_date', d.to_date, 'keys', (select string_agg(case k
    when 'price' then 'تسعير المقاولات' when 'gm' then 'موافقة المدير العام للمقاولات' when 'finance' then 'موافقة المالية للمقاولات' when 'price_final' then 'الاعتماد النهائي للمقاولات'
    when 'mprice' then 'تسعير الصيانة' when 'mprop' then 'موافقة مسؤول قسم العقار' when 'mgm' then 'موافقة المدير العام للصيانة' when 'mfinance' then 'موافقة المالية للصيانة'
    when 'mprice_final' then 'الاعتماد النهائي للصيانة' end, '، ') from unnest(d.keys) k));
  insert into audit_log (user_id, user_name, action, table_name, record_id, label, old_data, new_data)
  values (auth.uid(), uname, case when p_end then 'delete' else 'insert' end, 'deputies', p_id::text, left(d.dname || ' نيابة عن ' || d.pname, 200),
          case when p_end then info end, case when not p_end then info end);
end $$;
revoke all on function public.deputy_note(bigint, boolean) from public, anon, authenticated;

create or replace function public.set_deputy(p_principal uuid, p_deputy uuid, p_keys text[], p_from date, p_to date, p_cross boolean default false)
returns bigint language plpgsql security definer set search_path = public as $$
declare p record; s record; k text; new_id bigint;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  perform pg_advisory_xact_lock(hashtext('public.deputies'));   -- نيابتان في اللحظة نفسها لا تتداخلان
  if p_from is null or p_to is null or p_to < p_from or p_to < kw_today() then raise exception 'DEPUTY_DATES'; end if;
  if p_principal is not distinct from p_deputy then raise exception 'DEPUTY_SAME'; end if;
  select * into p from profiles where id = p_principal and active;
  if not found then raise exception 'DEPUTY_INACTIVE'; end if;
  select * into s from profiles where id = p_deputy and active;
  if not found then raise exception 'DEPUTY_INACTIVE'; end if;
  if coalesce(cardinality(p_keys), 0) = 0 then raise exception 'DEPUTY_KEYS'; end if;
  foreach k in array p_keys loop
    if k is null or k <> all (array['price', 'gm', 'finance', 'price_final', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final'])
       or not perm_eff(p.role::text, p.perms, k) then raise exception 'DEPUTY_KEYS'; end if;
  end loop;
  -- من يعمل على قسائم محددة لا يرى كل الطلبات، فتقف طلبات بقية القسائم
  if user_buildings(p_deputy) is not null or user_buildings(p_principal) is not null then raise exception 'DEPUTY_SCOPED'; end if;
  if exists (select 1 from deputies d where d.ended_at is null and d.principal_id = p_principal and d.keys && p_keys
              and d.from_date <= p_to and d.to_date >= p_from) then raise exception 'DEPUTY_OVERLAP'; end if;
  if exists (select 1 from deputies d where d.ended_at is null and d.principal_id = p_deputy and d.from_date <= p_to and d.to_date >= p_from) then
    raise exception 'DEPUTY_AWAY';
  end if;
  if exists (select 1 from deputies d where d.ended_at is null and d.deputy_id = p_principal and d.from_date <= p_to and d.to_date >= p_from) then
    raise exception 'DEPUTY_BUSY';
  end if;
  if not coalesce(p_cross, false) and (
       (p_keys && array['price', 'gm', 'finance', 'price_final']
        and not exists (select 1 from unnest(array['view_requests', 'see_all_pr', 'price', 'gm', 'finance', 'price_final']) x where perm_eff(s.role::text, s.perms, x)))
    or (p_keys && array['mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final']
        and not exists (select 1 from unnest(array['view_mrequests', 'see_all_mpr', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final']) x where perm_eff(s.role::text, s.perms, x)))) then
    raise exception 'DEPUTY_CROSS';
  end if;
  insert into deputies (principal_id, deputy_id, keys, from_date, to_date, created_by)
  values (p_principal, p_deputy, array(select distinct unnest(p_keys)), p_from, p_to, auth.uid()) returning id into new_id;
  perform deputy_note(new_id, false);
  return new_id;
end $$;
revoke all on function public.set_deputy(uuid, uuid, text[], date, date, boolean) from public, anon;
grant execute on function public.set_deputy(uuid, uuid, text[], date, date, boolean) to authenticated;

-- رجع قبل موعده: تنتهي النيابة الآن
create or replace function public.end_deputy(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  update deputies set ended_at = now() where id = p_id and ended_at is null and to_date >= kw_today();
  if found then perform deputy_note(p_id, true); end if;
end $$;
revoke all on function public.end_deputy(bigint) from public, anon;
grant execute on function public.end_deputy(bigint) to authenticated;
