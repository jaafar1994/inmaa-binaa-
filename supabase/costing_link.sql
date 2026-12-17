-- =====================================================================
--  الربط مع نظام التكاليف (كما هو مطبّق على قاعدة البيانات)
--  - رمز سري واحد في costing_export_secret (لا يتغيّر عند إعادة التشغيل)
--  - قائمة المسموح لهم اختيارية: تُفعَّل من الإعدادات (app_settings.costing_allowlist)
--  - رقم الجوال في profiles يغيّره المدير فقط
--  يمكن تشغيله أكثر من مرة، ولا يعرض الرمز.
-- =====================================================================

-- ============================================================================
-- يشغّله صاحب «نظام إدارة المشتريات والمخازن» مرة وحدة في SQL Editor عنده.
-- Run ONCE in the warehouse / purchasing Supabase project (inmaa-binaa).
--
-- يفتح نافذة قراءة فقط لنظام التكاليف: أوامر الشراء المدفوعة فقط (المبلغ والمورد والبنود والقسيمة).
-- لا يغيّر أي جدول ولا أي شاشة في النظام، ولا يعطي أي وصول للمستخدمين أو الأرصدة أو أي شي ثاني.
-- محمي برمز سري يُنشأ هنا تلقائياً ويُعرض مرة وحدة في آخر السكربت.
-- Read-only, paid purchase orders only, protected by a random secret token.
--
-- قاعدة الحساب (قرار صاحب نظام التكاليف): أمر الشراء ينحسب مصروف على القسيمة لما يندفع،
-- بتاريخ الدفع، بقيمة الأمر ناقص المرتجعات. أوامر المخزن الرئيسي تطلع باسم المخزن.
-- ============================================================================

-- 1) the secret token (its own table that no app user can read)
create table if not exists public.costing_export_secret (
  id int primary key default 1 check (id = 1),
  token text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  created_at timestamptz not null default now()
);
alter table public.costing_export_secret enable row level security;   -- no policies = nobody can read it via the API
revoke all on public.costing_export_secret from anon, authenticated;
insert into public.costing_export_secret (id) values (1) on conflict do nothing;

-- 2) the export function. Safe to run again: the token stays the same.
drop function if exists public.export_expenses_for_costing(text);
create function public.export_expenses_for_costing(p_token text)
returns table (
  id bigint, ref text, exp_date date, building text, unit text, kind text, category text, vendor text,
  description text, invoice_no text, amount numeric, discount numeric, items jsonb,
  purchase_id bigint, pay_method text, created_at timestamptz,
  entered_by text, approved_by text, notes text
)
language plpgsql stable security definer set search_path = public as $$
begin
  if p_token is null or p_token is distinct from (select s.token from public.costing_export_secret s where s.id = 1) then
    raise exception 'invalid token';
  end if;
  return query
  with lines as (
    select l.order_id, l.item_id, l.quantity, l.unit_price, l.unit,
           l.quantity * l.unit_price as value,
           i.name_ar as item_name, c.name_ar as cat_name
      from public.purchase_order_lines l
      join public.items i on i.id = l.item_id
      left join public.categories c on c.id = i.category_id
  ),
  ret as (
    select r.order_id, sum(rl.quantity * rl.unit_price) as value
      from public.purchase_returns r join public.purchase_return_lines rl on rl.return_id = r.id
     group by r.order_id
  )
  select 10000000000 + o.id,                                            -- ids from 10e9 up = this system
         o.number,
         coalesce((o.paid_at at time zone 'Asia/Kuwait')::date, o.order_date),
         coalesce(b.name_ar, w.name_ar),
         bu.unit_no,
         'items'::text,
         (select l.cat_name from lines l where l.order_id = o.id and l.cat_name is not null
            group by l.cat_name order by sum(l.value) desc limit 1),     -- the order's main category
         s.name,
         'أمر شراء ' || coalesce(o.number, o.id::text),
         o.invoice_no,
         round((select sum(l.value) from lines l where l.order_id = o.id), 3),
         round(coalesce(ret.value, 0), 3),
         (select jsonb_agg(jsonb_build_object('item', l.item_name, 'category', l.cat_name, 'qty', l.quantity,
                   'unit', l.unit, 'price', l.unit_price, 'total', round(l.value, 3)) order by l.value desc)
            from lines l where l.order_id = o.id),
         null::bigint,
         o.payment_method,
         o.created_at,
         coalesce(pc.full_name, pc.email),
         coalesce(pa.full_name, pa.email),
         o.notes
    from public.purchase_orders o
    join public.warehouses w on w.id = o.warehouse_id
    left join public.buildings b on b.warehouse_id = o.warehouse_id
    left join public.building_units bu on bu.id = o.unit_id
    left join public.suppliers s on s.id = o.supplier_id
    left join ret on ret.order_id = o.id
    left join public.profiles pc on pc.id = o.created_by
    left join public.profiles pa on pa.id = o.approved_by
   where o.paid and o.status <> 'cancelled'
     and exists (select 1 from lines l where l.order_id = o.id and l.value > 0)
   order by 1;
end $$;

-- only reachable with the token; the costing system calls it with the publishable (anon) key
revoke all on function public.export_expenses_for_costing(text) from public;
grant execute on function public.export_expenses_for_costing(text) to anon, authenticated;


-- ============================================================================
-- الجزء الثاني: الاعتمادات من نظام التكاليف (نظام التكاليف = الواجهة، هذا النظام يشتغل بالخلفية)
-- Part 2: purchase-request approvals from the costing system.
--
-- كل قرار يُنفَّذ باسم صاحب الإيميل نفسه وبصلاحياته هو في هذا النظام (نفس دالة pr_action ونفس التنبيهات)،
-- يعني ما ينعطى أحد صلاحية زيادة. الشخص لازم يكون عنده حساب فعّال هنا بنفس إيميله في نظام التكاليف.
-- Every decision runs as that e-mail's own account, through the system's own pr_action,
-- so this system's permissions, building scope, history and notifications all still apply.
-- ============================================================================

-- remove the older versions of these functions (before the mobile number was added), if they were installed
drop function if exists public.costing_whoami(text, text);
drop function if exists public.costing_pr_inbox(text, text);
drop function if exists public.costing_pr_action(text, text, bigint, text, text);
drop function if exists public.costing_pr_refs(text, text);
drop function if exists public.costing_pr_create(text, text, jsonb, jsonb);
drop function if exists public.costing_pr_mine(text, text);
drop function if exists public.costing_po_receivable(text, text);
drop function if exists public.costing_po_receive(text, text, bigint, jsonb, text);
drop function if exists public.costing_stock(text, text);
drop function if exists public.costing_transfer(text, text, bigint, bigint, bigint, numeric, text);
drop function if exists public.costing_as(text, text);

-- mobile number on each account (for staff without e-mail): the admin fills it here, e.g. from Table Editor → profiles
alter table public.profiles add column if not exists mobile text;
create or replace function public.costing_mobile(p text)
returns text language sql immutable as $$
  select case when d ~ '^[0-9]{8}$' then '965' || d when d ~ '^[0-9]{10,15}$' then d end
  from (select regexp_replace(regexp_replace(translate(coalesce(p, ''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '[^0-9]', '', 'g'), '^00', '') as d) x
$$;

-- act as the account with this e-mail for the rest of this call (auth.uid() returns it)
-- allow-list of e-mails or mobile numbers that may be used from the costing system
create table if not exists public.costing_allowed_emails (
  email text primary key check (email = lower(trim(email))),
  added_at timestamptz not null default now()
);
alter table public.costing_allowed_emails enable row level security;
revoke all on public.costing_allowed_emails from anon, authenticated;
-- the admin manages the list from Settings (the list only applies when app_settings.costing_allowlist.on = true)
drop policy if exists costing_allowed_admin on public.costing_allowed_emails;
create policy costing_allowed_admin on public.costing_allowed_emails for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');
grant select, insert, delete on public.costing_allowed_emails to authenticated;

-- only an admin may set or change an account's mobile (users can edit their own profile row otherwise)
create or replace function public.guard_profile_mobile() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.mobile is distinct from old.mobile and auth.uid() is not null and not public.has_role(array['admin']) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_guard_profile_mobile on public.profiles;
create trigger trg_guard_profile_mobile before update of mobile on public.profiles
  for each row execute function public.guard_profile_mobile();

create or replace function public.costing_as(p_token text, p_email text, p_mobile text default null)
returns uuid language plpgsql volatile security definer set search_path = public as $$
declare v uuid;
begin
  if p_token is null or p_token is distinct from (select s.token from public.costing_export_secret s where s.id = 1) then
    raise exception 'invalid token';
  end if;
  -- the same person: same e-mail, or (for staff without e-mail) the same mobile number
  select p.id into v from public.profiles p where nullif(trim(p_email), '') is not null and lower(p.email) = lower(trim(p_email)) and p.active;
  if v is null and public.costing_mobile(p_mobile) is not null then
    if (select count(*) from public.profiles p where public.costing_mobile(p.mobile) = public.costing_mobile(p_mobile) and p.active) > 1 then
      raise exception 'MOBILE_NOT_UNIQUE';
    end if;
    select p.id into v from public.profiles p where public.costing_mobile(p.mobile) = public.costing_mobile(p_mobile) and p.active;
  end if;
  if v is null then raise exception 'NO_ACCOUNT'; end if;
  -- allow-list (warehouse side): the matched account's e-mail or mobile must be listed in costing_allowed_emails
  if coalesce((select (s.value ->> 'on')::boolean from public.app_settings s where s.key = 'costing_allowlist'), false)
     and not exists (select 1 from public.costing_allowed_emails a, public.profiles p where p.id = v
                 and (a.email = lower(p.email)
                      or (a.email not like '%@%' and public.costing_mobile(a.email) is not null and public.costing_mobile(a.email) = public.costing_mobile(p.mobile)))) then
    raise exception 'NOT_LINKED';
  end if;
  perform set_config('request.jwt.claim.sub', v::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', v, 'role', 'authenticated', 'email', coalesce(nullif(p_email, ''), p_mobile))::text, true);
  return v;
end $$;
revoke all on function public.costing_as(text, text, text) from public, anon, authenticated;

-- what this person may do here
drop function if exists public.costing_whoami(text, text, text);
create function public.costing_whoami(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  return (select jsonb_build_object('name', coalesce(p.full_name, p.email), 'role', p.role,
            'gm', has_perm('gm'), 'finance', has_perm('finance'), 'price', has_perm('price'),
            'pr', has_perm('pr'), 'receive', has_perm('receive'), 'move', has_perm('move'),
            -- every permission of this account, exactly as set in the warehouse system (role default + the admin's overrides)
            'perms', (select jsonb_object_agg(k, has_perm(k)) from unnest(array[
              'view_dashboard', 'view_stock', 'view_movements', 'view_buildings', 'view_items', 'view_categories', 'view_warehouses',
              'view_requests', 'view_orders', 'view_suppliers', 'view_reports',
              'view_rep_valuation', 'view_rep_low', 'view_rep_consumption', 'view_rep_units', 'view_rep_movements',
              'view_rep_purchases', 'view_rep_payments', 'view_rep_returns', 'view_rep_suppliers',
              'pr', 'pr_store', 'see_all_pr', 'rfq', 'price', 'gm', 'finance', 'po', 'approve',
              'receive', 'move', 'warehouses', 'buildings', 'items', 'categories', 'suppliers', 'delete']) k),
            'building_ids', to_jsonb(coalesce(p.building_ids, '{}')))
          from public.profiles p where p.id = v);
end $$;

-- requests waiting for THIS person's decision (only those they are allowed to see)
drop function if exists public.costing_pr_inbox(text, text, text);
create function public.costing_pr_inbox(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  return coalesce((
    select jsonb_agg(x order by x ->> 'created_at') from (
      select jsonb_build_object(
        'id', r.id, 'number', r.number, 'status', r.status, 'created_at', r.created_at, 'needed_by', r.needed_by,
        'building', coalesce(b.name_ar, w.name_ar), 'unit', bu.unit_no, 'supplier', s.name,
        'requested_by', coalesce(pq.full_name, pq.email), 'type', r.request_type,
        'notes', r.notes, 'last_comment', r.last_comment,
        'total', (select round(sum(l.quantity * coalesce(l.unit_price, 0)), 3) from public.purchase_request_lines l where l.request_id = r.id),
        'lines', (select jsonb_agg(jsonb_build_object('item', i.name_ar, 'qty', l.quantity, 'unit', coalesce(l.unit, i.unit),
                    'price', l.unit_price, 'note', l.note) order by l.id)
                    from public.purchase_request_lines l join public.items i on i.id = l.item_id where l.request_id = r.id),
        'history', (select jsonb_agg(jsonb_build_object('action', e.action, 'by', coalesce(pe.full_name, pe.email), 'at', e.created_at, 'comment', e.comment) order by e.id)
                    from public.purchase_request_events e left join public.profiles pe on pe.id = e.user_id where e.request_id = r.id),
        'actions', case r.status::text
          when 'priced' then to_jsonb(array['gm_approve', 'gm_return', 'gm_reject'])
          when 'gm_approved' then to_jsonb(array['fin_approve', 'fin_return', 'fin_reject'])
          when 'fin_approved' then to_jsonb(array['final_approve']) end
      ) as x
      from public.purchase_requests r
      left join public.warehouses w on w.id = r.warehouse_id
      left join public.buildings b on b.warehouse_id = r.warehouse_id
      left join public.building_units bu on bu.id = r.unit_id
      left join public.suppliers s on s.id = r.supplier_id
      left join public.profiles pq on pq.id = r.requested_by
      where public.can_see_pr(r.requested_by) and (public.wh_ok(r.warehouse_id) or r.requested_by = v)
        and ((r.status::text = 'priced' and has_perm('gm'))
          or (r.status::text = 'gm_approved' and has_perm('finance'))
          or (r.status::text = 'fin_approved' and has_perm('price')))
    ) q), '[]'::jsonb);
end $$;

-- take a decision as that person (approve / return / reject / final approve = issue the PO)
drop function if exists public.costing_pr_action(text, text, bigint, text, text, text);
create function public.costing_pr_action(p_token text, p_email text, p_id bigint, p_action text, p_comment text default null, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile); po bigint;
begin
  if p_action not in ('gm_approve', 'gm_return', 'gm_reject', 'fin_approve', 'fin_return', 'fin_reject', 'final_approve') then
    raise exception 'INVALID_ACTION';
  end if;
  if not exists (select 1 from public.purchase_requests r where r.id = p_id
                 and public.can_see_pr(r.requested_by) and (public.wh_ok(r.warehouse_id) or r.requested_by = v)) then
    raise exception 'NOT_ALLOWED';
  end if;
  po := public.pr_action(p_id, p_action, p_comment);
  return jsonb_build_object('ok', true, 'status', (select status from public.purchase_requests where id = p_id),
    'po', (select number from public.purchase_orders where id = po));
end $$;

revoke all on function public.costing_whoami(text, text, text), public.costing_pr_inbox(text, text, text),
  public.costing_pr_action(text, text, bigint, text, text, text) from public;
grant execute on function public.costing_whoami(text, text, text), public.costing_pr_inbox(text, text, text),
  public.costing_pr_action(text, text, bigint, text, text, text) to anon, authenticated;

-- ============================================================================
-- الجزء الثالث: إنشاء طلب شراء من نظام التكاليف + متابعة طلباتي
-- Part 3: create a purchase request from the costing system, and follow my requests.
-- نفس القواعد: باسم صاحب الإيميل، وبنفس شروط هذا النظام (صلاحية طلب شراء، والقسائم المسموحة له).
-- ============================================================================

-- lists for the request form: sites / stores this person may order for, their units, items, units of measure
drop function if exists public.costing_pr_refs(text, text, text);
create function public.costing_pr_refs(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  return jsonb_build_object(
    'can_pr', has_perm('pr'), 'can_store', has_perm('pr_store') or has_perm('price'),
    'warehouses', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'name', coalesce(b.name_ar, w.name_ar), 'kind', w.kind, 'building_id', b.id) order by w.kind desc, coalesce(b.name_ar, w.name_ar))
        from public.warehouses w left join public.buildings b on b.warehouse_id = w.id
        where w.active and public.wh_ok(w.id)), '[]'::jsonb),
    'units', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'building_id', u.building_id, 'unit_no', u.unit_no) order by u.unit_no)
        from public.building_units u where public.bld_ok(u.building_id)), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'name', i.name_ar, 'unit', i.unit, 'category', c.name_ar) order by i.name_ar)
        from public.items i left join public.categories c on c.id = i.category_id where i.active), '[]'::jsonb));
end $$;

-- new request: p_head {warehouse_id, unit_id, store, request_type, needed_by, notes}, p_lines [{item_id, quantity, unit, note}]
drop function if exists public.costing_pr_create(text, text, jsonb, jsonb, text);
create function public.costing_pr_create(p_token text, p_email text, p_head jsonb, p_lines jsonb, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile); wh bigint := (p_head ->> 'warehouse_id')::bigint;
  st boolean := coalesce((p_head ->> 'store')::boolean, false); rid bigint;
begin
  if not (has_perm('pr') or has_perm('pr_store')) then raise exception 'NOT_ALLOWED'; end if;
  if wh is null or not public.wh_ok(wh) then raise exception 'NOT_ALLOWED'; end if;
  if not st and not exists (select 1 from public.warehouses w where w.id = wh and w.kind = 'site') then raise exception 'NEED_SITE'; end if;
  if coalesce(jsonb_array_length(p_lines), 0) = 0 then raise exception 'NEED_LINES'; end if;
  if coalesce(p_head ->> 'request_type', '') not in ('maintenance', 'contracting') then raise exception 'NEED_TYPE'; end if;
  insert into public.purchase_requests (warehouse_id, unit_id, direct_unit, request_type, needed_by, notes, requested_by)
  values (wh, case when st then null else (p_head ->> 'unit_id')::bigint end, not st, p_head ->> 'request_type',
          nullif(p_head ->> 'needed_by', '')::date, nullif(trim(coalesce(p_head ->> 'notes', '')), ''), v)
  returning id into rid;
  insert into public.purchase_request_lines (request_id, item_id, quantity, unit, note)
  select rid, (l ->> 'item_id')::bigint, (l ->> 'quantity')::numeric, nullif(l ->> 'unit', ''), nullif(trim(coalesce(l ->> 'note', '')), '')
    from jsonb_array_elements(p_lines) l;
  return jsonb_build_object('id', rid, 'number', (select number from public.purchase_requests where id = rid));
end $$;

-- my own requests (last 90 days) and where they stand
drop function if exists public.costing_pr_mine(text, text, text);
create function public.costing_pr_mine(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'number', r.number, 'status', r.status, 'created_at', r.created_at,
      'building', coalesce(b.name_ar, w.name_ar), 'last_comment', r.last_comment,
      'po', (select o.number from public.purchase_orders o where o.id = r.po_id),
      'total', (select round(sum(l.quantity * coalesce(l.unit_price, 0)), 3) from public.purchase_request_lines l where l.request_id = r.id),
      'lines', (select count(*) from public.purchase_request_lines l where l.request_id = r.id)) order by r.created_at desc)
    from public.purchase_requests r
    left join public.warehouses w on w.id = r.warehouse_id
    left join public.buildings b on b.warehouse_id = r.warehouse_id
    where r.requested_by = v and r.created_at > now() - interval '90 days'), '[]'::jsonb);
end $$;

revoke all on function public.costing_pr_refs(text, text, text), public.costing_pr_create(text, text, jsonb, jsonb, text),
  public.costing_pr_mine(text, text, text) from public;
grant execute on function public.costing_pr_refs(text, text, text), public.costing_pr_create(text, text, jsonb, jsonb, text),
  public.costing_pr_mine(text, text, text) to anon, authenticated;

-- ============================================================================
-- الجزء الرابع: الاستلام (أوامر الشراء) والتسليم (تحويل من مخزن لقسيمة)
-- Part 4: receive purchase orders, and deliver stock (transfer between warehouses).
-- عبر دوال النظام نفسها receive_po_batch و transfer_stock، باسم صاحب الإيميل وبصلاحياته.
-- ============================================================================

-- purchase orders waiting to be received in places this person may receive for
drop function if exists public.costing_po_receivable(text, text, text);
create function public.costing_po_receivable(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  if not has_perm('receive') then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'number', o.number, 'status', o.status, 'order_date', o.order_date,
      'building', coalesce(b.name_ar, w.name_ar), 'supplier', s.name,
      'lines', (select jsonb_agg(jsonb_build_object('line_id', l.id, 'item', i.name_ar, 'unit', coalesce(nullif(l.unit, ''), i.unit),
                  'qty', l.quantity, 'received', l.received_qty, 'remaining', l.quantity - l.received_qty) order by l.id)
                from public.purchase_order_lines l join public.items i on i.id = l.item_id where l.order_id = o.id))
      order by o.order_date, o.id)
    from public.purchase_orders o
    join public.warehouses w on w.id = o.warehouse_id
    left join public.buildings b on b.warehouse_id = o.warehouse_id
    left join public.suppliers s on s.id = o.supplier_id
    where o.status in ('approved', 'sent', 'partially_received') and public.wh_ok(o.warehouse_id)), '[]'::jsonb);
end $$;

-- receive: p_lines [{line_id, qty}]
drop function if exists public.costing_po_receive(text, text, bigint, jsonb, text, text);
create function public.costing_po_receive(p_token text, p_email text, p_order_id bigint, p_lines jsonb, p_note text default null, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  perform public.receive_po_batch(p_order_id, p_lines, p_note);
  return jsonb_build_object('ok', true, 'status', (select status from public.purchase_orders where id = p_order_id));
end $$;

-- stock this person may move, by warehouse
drop function if exists public.costing_stock(text, text, text);
create function public.costing_stock(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  return jsonb_build_object('can_move', has_perm('move'),
    'warehouses', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'name', coalesce(b.name_ar, w.name_ar), 'kind', w.kind, 'mine', public.wh_ok(w.id)) order by w.kind, coalesce(b.name_ar, w.name_ar))
        from public.warehouses w left join public.buildings b on b.warehouse_id = w.id where w.active), '[]'::jsonb),
    'stock', coalesce((select jsonb_agg(jsonb_build_object('warehouse_id', st.warehouse_id, 'item_id', st.item_id, 'item', i.name_ar, 'unit', i.unit, 'qty', st.quantity) order by i.name_ar)
        from public.stock st join public.items i on i.id = st.item_id where st.quantity > 0 and public.wh_ok(st.warehouse_id)), '[]'::jsonb));
end $$;

-- deliver: move stock from one warehouse to another (e.g. main store -> a site)
drop function if exists public.costing_transfer(text, text, bigint, bigint, bigint, numeric, text, text);
create function public.costing_transfer(p_token text, p_email text, p_item bigint, p_from bigint, p_to bigint, p_qty numeric, p_note text default null, p_mobile text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  perform public.transfer_stock(p_item, p_from, p_to, p_qty, p_note);
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.costing_po_receivable(text, text, text), public.costing_po_receive(text, text, bigint, jsonb, text, text),
  public.costing_stock(text, text, text), public.costing_transfer(text, text, bigint, bigint, bigint, numeric, text, text) from public;
grant execute on function public.costing_po_receivable(text, text, text), public.costing_po_receive(text, text, bigint, jsonb, text, text),
  public.costing_stock(text, text, text), public.costing_transfer(text, text, bigint, bigint, bigint, numeric, text, text) to anon, authenticated;


-- used only by the costing-session edge function (service role): checks the token + e-mail/mobile + optional allow-list
create or replace function public.costing_resolve_user(p_token text, p_email text, p_mobile text default null)
returns uuid language plpgsql volatile security definer set search_path = public as $$
begin
  return public.costing_as(p_token, p_email, p_mobile);
end $$;
revoke all on function public.costing_resolve_user(text, text, text) from public, anon, authenticated;
grant execute on function public.costing_resolve_user(text, text, text) to service_role;
