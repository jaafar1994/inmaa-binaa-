-- =====================================================================
--  مراجعة الأمان (31 ديسمبر 2026) — الجزء 1 من 2
--  يُطبَّق قبل نشر الواجهة الجديدة، وبعد نشر دوال الخادم (grg-login و grg-activate و grg-account).
--  لا يغيّر أي سجل موجود. آمن للتشغيل أكثر من مرة.
-- =====================================================================
begin;
set local lock_timeout = '5s';

-- ---------------------------------------------------------------------
-- 1) الحساب الذي تنشئه دالة الخادم (app_metadata.grg_verified) يأخذ صلاحياته المعتمدة فوراً،
--    وأي حساب آخر ينتظر تفعيل المدير.
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
 returns trigger language plpgsql security definer set search_path to 'public'
as $$
declare v_first boolean := not exists (select 1 from public.profiles);
begin
  insert into public.profiles (id, email, full_name, role, perms, building_ids, active)
  values (new.id, new.email,
    left(coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), split_part(new.email, '@', 1)), 200),
    case when v_first then 'admin'::app_role else 'viewer'::app_role end, '{}'::jsonb, '{}'::bigint[], v_first);
  return new;
end $$;

-- دالة الخادم أنشأت الحساب بعد التحقق من الموظف: يأخذ الدور والصلاحيات المعتمدة
create or replace function public.grg_verified_user()
 returns trigger language plpgsql security definer set search_path to 'public'
as $$
declare a public.grg_approvals; v_admin uuid; v_sub text := current_setting('request.jwt.claim.sub', true); v_claims text := current_setting('request.jwt.claims', true);
begin
  if coalesce(new.raw_app_meta_data->>'grg_verified', '') <> 'true'
     or coalesce(old.raw_app_meta_data->>'grg_verified', '') = 'true' then return new; end if;
  select * into a from public.grg_approvals where email = lower(trim(new.email)) and used_at is null for update;
  if a.email is null then return new; end if;
  -- تغيير الدور والتفعيل مسموحان لمدير النظام فقط (guard_profile_role): يُنفَّذ الاعتماد باسم المدير الذي منحه
  select p.id into v_admin from public.profiles p where p.role = 'admin' and p.active order by p.created_at limit 1;
  if v_admin is null then return new; end if;
  perform set_config('app.grg_perm', 'on', true);
  perform set_config('request.jwt.claim.sub', v_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated')::text, true);
  update public.profiles p
     set role = a.role, perms = coalesce(a.perms, '{}'::jsonb), building_ids = coalesce(a.building_ids, '{}'::bigint[]),
         whatsapp = coalesce(a.whatsapp, p.whatsapp), full_name = coalesce(nullif(a.full_name, ''), p.full_name), active = true
   where p.id = new.id and not p.active;
  perform set_config('app.grg_perm', '', true);
  perform set_config('request.jwt.claim.sub', coalesce(v_sub, ''), true);
  perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);
  update public.grg_approvals set used_at = now() where email = a.email;
  return new;
end $$;
drop trigger if exists on_auth_user_grg_verified on auth.users;
create trigger on_auth_user_grg_verified after update of raw_app_meta_data on auth.users
  for each row execute function public.grg_verified_user();

-- تنبيه المدير بالحساب المنتظر: في آخر العملية، حتى لا يصل تنبيه لحساب فُعِّل في اللحظة نفسها
create or replace function public.notify_pending_user()
 returns trigger language plpgsql security definer set search_path to 'public'
as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = new.id;
  if p.id is not null and not p.active then
    perform notify_roles(array['admin'], null, 'user_pending', 'حساب جديد ينتظر تفعيلك', 'A new account is waiting for activation',
      left(coalesce(p.full_name, ''), 100) || ' — ' || p.email, '#/users');
  end if;
  return null;
end $$;
drop trigger if exists trg_profile_pending_notify on public.profiles;
create constraint trigger trg_profile_pending_notify after insert on public.profiles
  deferrable initially deferred for each row execute function public.notify_pending_user();

-- ---------------------------------------------------------------------
-- 2) الملفات: لا يُربط بالطلب أو الأمر إلا ملف من مجلده هو (أو مجلد الطلب والأمر المرتبطين ببعضهما)
-- ---------------------------------------------------------------------
create or replace function public.guard_file_paths()
 returns trigger language plpgsql security definer set search_path to 'public'
as $$
declare n jsonb := to_jsonb(new); o jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end;
        v_old text[]; v_path text; m text[]; v bigint; ok boolean;
begin
  if tg_op = 'UPDATE' and (n->'invoice_path', n->'proof_path', n->'invoice_files', n->'proof_files')
     is not distinct from (o->'invoice_path', o->'proof_path', o->'invoice_files', o->'proof_files') then return new; end if;
  select array_agg(x) into v_old from (
    select o->>'invoice_path' x union select o->>'proof_path'
    union select e->>'path' from jsonb_array_elements(case when jsonb_typeof(o->'invoice_files') = 'array' then o->'invoice_files' else '[]' end) e
    union select e->>'path' from jsonb_array_elements(case when jsonb_typeof(o->'proof_files') = 'array' then o->'proof_files' else '[]' end) e) s where x is not null;
  for v_path in
    select x from (
      select n->>'invoice_path' x union select n->>'proof_path'
      union select e->>'path' from jsonb_array_elements(case when jsonb_typeof(n->'invoice_files') = 'array' then n->'invoice_files' else '[]' end) e
      union select e->>'path' from jsonb_array_elements(case when jsonb_typeof(n->'proof_files') = 'array' then n->'proof_files' else '[]' end) e) s
     where nullif(x, '') is not null and x <> all (coalesce(v_old, '{}'))
  loop
    m := regexp_match(v_path, '^(?:proof/)?(pr|po)/([0-9]{1,15})/[A-Za-z0-9_.-]{1,120}$');
    if m is null then raise exception 'NOT_ALLOWED' using hint = 'FILE_PATH'; end if;
    v := m[2]::bigint;
    if tg_table_name = 'purchase_requests' then
      ok := case when m[1] = 'pr' then v = new.id
                 else v = (n->>'po_id')::bigint or exists (select 1 from purchase_orders x where x.id = v and x.request_id = new.id) end;
    else
      ok := case when m[1] = 'po' then v = new.id
                 else v = (n->>'request_id')::bigint or exists (select 1 from purchase_requests x where x.id = v and x.po_id = new.id) end;
    end if;
    if ok is not true then raise exception 'NOT_ALLOWED' using hint = 'FILE_PATH'; end if;
  end loop;
  return new;
end $$;
drop trigger if exists trg_zy_file_paths on public.purchase_requests;
create trigger trg_zy_file_paths before insert or update on public.purchase_requests for each row execute function public.guard_file_paths();
drop trigger if exists trg_zy_file_paths on public.purchase_orders;
create trigger trg_zy_file_paths before insert or update on public.purchase_orders for each row execute function public.guard_file_paths();
alter table public.supplier_ledger drop constraint if exists supplier_ledger_proof_shape;
alter table public.supplier_ledger add constraint supplier_ledger_proof_shape check (proof_path is null or proof_path ~ '^proof/sup/[0-9]{1,15}/[A-Za-z0-9_.-]{1,120}$');
alter table public.unit_warranties drop constraint if exists unit_warranties_doc_shape;
alter table public.unit_warranties add constraint unit_warranties_doc_shape check (doc_path is null or doc_path ~ '^warranty/[0-9]{1,15}/[A-Za-z0-9_.-]{1,120}$');

-- ملف الطلب الذي لم يصبح أمر شراء يفتحه من يرى الطلب نفسه فقط، لا كل من يرى أوامر الشراء
do $$
declare d text := pg_get_functiondef('public.doc_file_ok(text)'::regprocedure);
        a text := 'where r.id = v and po_ok(r.request_type, r.warehouse_id))) or pr_file_ok(p_name)';
        b text := 'where r.id = v and po_ok(r.request_type, r.warehouse_id)' || chr(10)
               || '                                  and (r.po_id is not null or exists (select 1 from purchase_orders o where o.request_id = r.id)))) or pr_file_ok(p_name)';
begin
  if position(b in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'doc_file_ok changed: review by hand'; end if;
  execute replace(d, a, b);
end $$;

-- ---------------------------------------------------------------------
-- 3) الكمية المستلمة تُكتب من شاشة الاستلام فقط، وحركة المخزن المباشرة لا تنتحل مستنداً
-- ---------------------------------------------------------------------
create or replace function public.guard_received_qty()
 returns trigger language plpgsql set search_path to 'public'
as $$
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'INSERT' then new.received_qty := 0;
  elsif new.received_qty is distinct from old.received_qty then raise exception 'NOT_ALLOWED'; end if;
  return new;
end $$;
drop trigger if exists trg_a_guard_received on public.purchase_order_lines;
create trigger trg_a_guard_received before insert or update on public.purchase_order_lines for each row execute function public.guard_received_qty();

create or replace function public.guard_movement_ref()
 returns trigger language plpgsql set search_path to 'public'
as $$
begin
  if current_user <> 'authenticated' then return new; end if;
  if coalesce(new.ref_type, 'manual') not in ('manual', 'excel') then raise exception 'NOT_ALLOWED'; end if;
  new.ref_id := null; new.ref_line_id := null; new.created_at := now();
  return new;
end $$;
drop trigger if exists trg_a_guard_ref on public.stock_movements;
create trigger trg_a_guard_ref before insert on public.stock_movements for each row execute function public.guard_movement_ref();

-- ---------------------------------------------------------------------
-- 4) حدود الحقول: طول كل نص، ومنع الأرقام غير الحقيقية (NaN واللانهاية) في كل الجداول التي يكتب فيها الموظف
-- ---------------------------------------------------------------------
do $$
declare r record;
begin
  for r in
    select k.relname t,
      string_agg(case when c.data_type = 'text' and not (k.relname = 'profiles' and c.column_name = 'signature')
        then format('(%I is null or length(%I) <= %s)', c.column_name, c.column_name,
          case when c.column_name ~ '(note|comment|address|location|url)' then 2000 else 300 end) end, ' and ') txt,
      string_agg(case when c.data_type = 'numeric' then format('(%I is null or (%I > ''-Infinity'' and %I < ''Infinity''))', c.column_name, c.column_name, c.column_name) end, ' and ') num,
      string_agg(case when c.column_name in ('invoice_files', 'proof_files') then format('(%I is null or length(%I::text) <= 30000)', c.column_name, c.column_name) end, ' and ') js
    from pg_class k join information_schema.columns c on c.table_schema = 'public' and c.table_name = k.relname
    where k.relnamespace = 'public'::regnamespace and k.relkind = 'r' and c.is_generated = 'NEVER'
      and k.relname not in ('audit_log', 'notifications', 'profile_signatures', 'push_subscriptions', 'backup_files', 'costing_export_secret', 'grg_perm_log')
    group by k.relname
  loop
    execute format('alter table public.%I drop constraint if exists %I', r.t, 'sec_len_' || r.t);
    execute format('alter table public.%I drop constraint if exists %I', r.t, 'sec_num_' || r.t);
    if coalesce(r.txt, r.js) is not null then
      execute format('alter table public.%I add constraint %I check (%s)', r.t, 'sec_len_' || r.t, concat_ws(' and ', r.txt, r.js)); end if;
    if r.num is not null then
      execute format('alter table public.%I add constraint %I check (%s)', r.t, 'sec_num_' || r.t, r.num); end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 5) أقل صلاحيات: لا تفريغ جداول ولا مشغّلات لحساب الموقع، والزائر لا يستدعي الدوال المساعدة
-- ---------------------------------------------------------------------
revoke truncate, references, trigger, maintain on all tables in schema public from anon, authenticated;
alter default privileges for role postgres in schema public revoke truncate, references, trigger, maintain on tables from anon, authenticated;

do $$
declare f record;
begin
  -- الدوال المتاحة للعموم بدون قصد: تبقى للموظف المسجل فقط
  for f in select p.oid::regprocedure s from pg_proc p
            where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
              and (p.proacl is null or exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0 and a.privilege_type = 'EXECUTE'))
              and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') loop
    execute format('grant execute on function %s to authenticated, service_role', f.s);
    execute format('revoke execute on function %s from public, anon', f.s);
  end loop;
  -- مسار بحث ثابت لكل دالة. دوال حساب الصلاحية الأربع مستثناة: لا تعمل بصلاحيات أعلى، وأسماؤها كاملة، وتثبيتها يضاعف زمن كل فحص صلاحية
  for f in select p.oid::regprocedure s from pg_proc p
            where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
              and p.proname not in ('perm_eff', 'perm_parents', 'role_perm_default', 'pr_key')
              and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')
              and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') loop
    execute format('alter function %s set search_path to ''public''', f.s);
  end loop;
end $$;
-- دوال المشغّلات لا تُستدعى مباشرة من أحد
revoke execute on function public.handle_new_user(), public.grg_verified_user(), public.notify_pending_user(), public.guard_file_paths(),
  public.guard_received_qty(), public.guard_movement_ref() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 6) حد المحاولات لدوال الخادم (الدخول ببيانات GRG والبحث في دليل الموظفين)
--    المفتاح يُخزَّن مشفّراً (بصمة) فلا يُحفظ بريد ولا عنوان جهاز
-- ---------------------------------------------------------------------
create table if not exists public.rate_limits (
  key text primary key, hits integer not null default 0, reset_at timestamptz not null);
alter table public.rate_limits enable row level security;
revoke all on public.rate_limits from anon, authenticated;
create or replace function public.rate_hit(p_key text, p_max integer, p_seconds integer)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
declare v integer; k text := encode(sha256(convert_to(left(p_key, 500), 'UTF8')), 'hex');
begin
  if random() < 0.02 then delete from rate_limits where reset_at < now(); end if;
  insert into rate_limits as r (key, hits, reset_at) values (k, 1, now() + make_interval(secs => p_seconds))
  on conflict (key) do update set hits = case when r.reset_at < now() then 1 else r.hits + 1 end,
                                  reset_at = case when r.reset_at < now() then excluded.reset_at else r.reset_at end
  returning hits into v;
  return v <= p_max;
end $$;
revoke execute on function public.rate_hit(text, integer, integer) from public, anon, authenticated;
grant execute on function public.rate_hit(text, integer, integer) to service_role;
grant all on public.rate_limits to service_role;

-- ---------------------------------------------------------------------
-- 7) بيانات الموظفين الخاصة: صاحب الحساب يقرأ سجله كاملاً، والمدير (أو من له صلاحية المستخدمين) يقرأ الكل
-- ---------------------------------------------------------------------
create or replace function public.profiles_full()
 returns setof public.profiles language sql stable security definer set search_path to 'public'
as $$
  select p.* from profiles p
   where my_role() is not null and (p.id = auth.uid() or my_role() = 'admin' or has_perm('users'))
$$;
revoke execute on function public.profiles_full() from public, anon;
grant execute on function public.profiles_full() to authenticated;
commit;
