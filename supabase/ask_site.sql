-- =====================================================================
--  خانة «اسأل الموقع»: دوال قراءة فقط يستعملها الخادم (supabase/functions/ask-site)
--  • تعمل كلها بصلاحيات صاحب السؤال نفسه (security invoker)، فتطبَّق عليه سياسات RLS
--    وقيد القسائم المسموحة، وفوقها فحص صلاحية القسم نفسه كما في الموقع.
--  • القسم المخفي عن الحساب يرجع denied بدون أي رقم.
--  • لا تكتب ولا تعدّل أي بيانات. الجدول الوحيد الجديد يعدّ أسئلة كل مستخدم في اليوم.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- مطابقة الأسماء بمرونة: كل كلمات البحث موجودة (بدون همزات و«ال»)، والرقم يطابق رقماً كاملاً (4 لا تطابق 40)
create or replace function public.ask_match(p_hay text, p_q text)
returns boolean language sql immutable set search_path = public as $$
  select coalesce(bool_and(case
      when w ~ '^[0-9]+$' then item_norm_name(p_hay) ~ ('(^|[^0-9])' || w || '([^0-9]|$)')
      else position(case when length(w) > 4 and w like 'ال%' then substr(w, 3) else w end in item_norm_name(p_hay)) > 0 end), true)
    from regexp_split_to_table(item_norm_name(p_q), '[\s/،,()-]+') w where w <> ''
$$;

create or replace function public.ask_today()
returns date language sql stable set search_path = public as $$ select (now() at time zone 'Asia/Kuwait')::date $$;

-- من يرى أرقام أوامر الشراء في الموقع: صفحة الأوامر، أو تقرير مشتريات مسموح له
create or replace function public.ask_sees_orders()
returns boolean language sql stable set search_path = public as $$
  select has_perm('view_orders') or (has_perm('view_reports')
     and (has_perm('view_rep_purchases') or has_perm('view_rep_payments') or has_perm('view_rep_monthly')))
$$;

-- أسماء القسائم المطابقة للبحث؛ وإن لم يطابق شيء تُعرض كل الأسماء المسموحة ليُختار منها
create or replace function public.ask_plot_names(p_plot text)
returns jsonb language sql stable set search_path = public as $$
  select case when nullif(btrim(p_plot), '') is null then null
    else coalesce(
      (select jsonb_build_object('matched', jsonb_agg(name_ar)) from buildings
        where ask_match(concat_ws(' ', name_ar, area), p_plot) having count(*) > 0),
      (select jsonb_build_object('matched', '[]'::jsonb, 'available', coalesce(jsonb_agg(name_ar), '[]'::jsonb)) from buildings)) end
$$;

-- ---------- أوامر الشراء والمصروف ----------
create or replace function public.ask_orders(
  p_from date default null, p_to date default null, p_plot text default null, p_supplier text default null,
  p_item text default null, p_number text default null, p_kind text default null, p_paid boolean default null,
  p_not_received boolean default null, p_group text default null)
returns jsonb language plpgsql stable set search_path = public as $$
declare res jsonb;
begin
  if not ask_sees_orders() then return jsonb_build_object('denied', 'purchase_orders'); end if;
  with o as (
    select o.id, o.number, o.status::text as status, o.order_date, o.due_date, o.received_date, coalesce(o.paid, false) as paid,
           o.invoice_no, coalesce(o.discount, 0) as discount, s.name as supplier, coalesce(b.name_ar, w.name_ar) as plot, u.unit_no
      from purchase_orders o
      left join suppliers s on s.id = o.supplier_id
      left join warehouses w on w.id = o.warehouse_id
      left join buildings b on b.warehouse_id = o.warehouse_id
      left join building_units u on u.id = o.unit_id
     where o.status not in ('draft', 'cancelled')
       and (p_from is null or o.order_date >= p_from) and (p_to is null or o.order_date <= p_to)
       and ask_match(concat_ws(' ', b.name_ar, w.name_ar, b.area), p_plot)
       and ask_match(s.name, p_supplier)
       and (nullif(btrim(p_number), '') is null or o.number ilike '%' || btrim(p_number))
       and (p_kind is null or (p_kind = 'maintenance') = (o.request_type is not distinct from 'maintenance'))
       and (p_paid is null or coalesce(o.paid, false) = p_paid)
       and (p_not_received is not true or o.status <> 'received')
  ), al as (
    select l.order_id, i.name_ar as item, c.name_ar as category, coalesce(l.unit, i.unit) as unit, l.quantity,
           l.quantity * l.unit_price as gross, sum(l.quantity * l.unit_price) over (partition by l.order_id) as order_gross
      from purchase_order_lines l join o on o.id = l.order_id
      join items i on i.id = l.item_id left join categories c on c.id = i.category_id
  ), l as (   -- خصم الأمر موزّع على بنوده بنسبة قيمتها، فمجموع البنود = صافي الأمر
    select al.*, case when order_gross > 0 then gross * (1 - o.discount / order_gross) else 0 end as net,
           o.supplier, o.plot, o.unit_no, to_char(o.order_date, 'YYYY-MM') as month
      from al join o on o.id = al.order_id where ask_match(item, p_item)
  ), g as (
    select case p_group when 'supplier' then supplier when 'plot' then plot when 'item' then item || ' (' || coalesce(unit, '') || ')'
                        when 'category' then category when 'month' then month when 'apartment' then concat_ws(' / ', plot, unit_no) end as name,
           sum(net) as net, sum(quantity) as qty, count(distinct order_id) as n
      from l group by 1
  ), d as (
    select o.*, x.net, x.items from o join (
      select order_id, sum(net) as net, string_agg(item || ' × ' || trim_scale(quantity) || ' ' || coalesce(unit, ''), '، ') as items
        from l group by order_id) x on x.order_id = o.id
  )
  select jsonb_strip_nulls(jsonb_build_object(
    'total_kwd', coalesce((select round(sum(net), 3) from d), 0),
    'orders_count', (select count(*) from d),
    'unpaid_kwd', coalesce((select round(sum(net), 3) from d where not paid), 0),
    'plots', ask_plot_names(p_plot),
    'groups', case when p_group is not null then (select jsonb_agg(jsonb_build_object('name', coalesce(name, 'غير محدد'),
        'kwd', round(net, 3), 'orders', n, 'quantity', case when p_group = 'item' then trim_scale(qty) end) order by net desc)
        from (select * from g order by net desc limit 40) t) end,
    'orders', (select jsonb_agg(jsonb_build_object('number', number, 'link', '#/orders/' || id, 'date', order_date, 'supplier', supplier,
        'plot', plot, 'apartment', unit_no, 'kwd', round(net, 3), 'status', status, 'paid', paid, 'payment_due', due_date,
        'received_date', received_date, 'invoice_no', invoice_no, 'items', left(items, 200)) order by order_date desc, id desc)
        from (select * from d order by order_date desc, id desc limit case when p_group is null then 25 else 5 end) t))) into res;
  return res;
end $$;

-- ---------- أسعار صنف عند الموردين (من أوامر الشراء) ----------
create or replace function public.ask_prices(p_item text)
returns jsonb language plpgsql stable set search_path = public as $$
declare res jsonb;
begin
  if not (ask_sees_orders() or has_perm('price') or has_perm('mprice')) then return jsonb_build_object('denied', 'purchase_prices'); end if;
  with p as (
    select i.name_ar as item, coalesce(l.unit, i.unit) as unit, s.name as supplier, l.unit_price, o.order_date, o.number, o.id
      from purchase_order_lines l join purchase_orders o on o.id = l.order_id
      join items i on i.id = l.item_id left join suppliers s on s.id = o.supplier_id
     where o.status not in ('draft', 'cancelled') and l.unit_price > 0 and ask_match(i.name_ar, p_item)
  ), g as (
    select item, unit, supplier, count(*) as n, min(unit_price) as min_price,
           (array_agg(unit_price order by order_date desc, id desc))[1] as last_price, max(order_date) as last_date,
           (array_agg(number order by order_date desc, id desc))[1] as number, (array_agg(id order by order_date desc, id desc))[1] as id
      from p group by item, unit, supplier
  )
  select jsonb_build_object(
    'prices', coalesce((select jsonb_agg(jsonb_build_object('item', item, 'unit', unit, 'supplier', supplier, 'last_price_kwd', last_price,
        'last_date', last_date, 'lowest_price_kwd', min_price, 'times_bought', n, 'number', number, 'link', '#/orders/' || id)
        order by item, unit, last_price) from (select * from g order by item, unit, last_price limit 60) t), '[]'::jsonb),
    'items_never_bought', coalesce((select jsonb_agg(name_ar) from (select name_ar from items i
        where nullif(btrim(p_item), '') is not null and ask_match(name_ar, p_item) and not exists (select 1 from p where p.item = i.name_ar) limit 15) t), '[]'::jsonb)) into res;
  return res;
end $$;

-- ---------- طلبات الشراء والصيانة ----------
-- صفحة الطلبات المخفية: لا يُرى منها إلا ما ينتظر إجراء صاحب الحساب نفسه (كما في الموقع)
create or replace function public.ask_requests(
  p_from date default null, p_to date default null, p_plot text default null, p_item text default null,
  p_number text default null, p_kind text default null, p_open boolean default null, p_late boolean default null)
returns jsonb language plpgsql stable set search_path = public as $$
declare res jsonb; money boolean;
begin
  if not (has_perm('view_requests') or has_perm('view_mrequests') or has_perm('price') or has_perm('gm') or has_perm('finance')
          or has_perm('mprice') or has_perm('mprop') or has_perm('mgm') or has_perm('mfinance')) then
    return jsonb_build_object('denied', 'purchase_requests');
  end if;
  money := ask_sees_orders() or has_perm('price') or has_perm('gm') or has_perm('finance')
           or has_perm('mprice') or has_perm('mgm') or has_perm('mfinance');
  with r as (
    select r.id, r.number, r.status::text as status, r.needed_by, (r.created_at at time zone 'Asia/Kuwait')::date as created,
           r.request_type is not distinct from 'maintenance' as maint, coalesce(b.name_ar, w.name_ar) as plot, u.unit_no,
           p.full_name as requester, coalesce(r.discount, 0) as discount,
           r.status::text not in ('draft', 'rejected', 'ordered', 'cancelled') as open,
           coalesce((select max(e.created_at) from purchase_request_events e
                      where e.request_id = r.id and e.action not in ('remind', 'admin_edit')), r.created_at) as since
      from purchase_requests r
      left join warehouses w on w.id = r.warehouse_id
      left join buildings b on b.warehouse_id = r.warehouse_id
      left join building_units u on u.id = r.unit_id
      left join profiles p on p.id = r.requested_by
     where r.status <> 'draft'
       and case when r.request_type is not distinct from 'maintenance'
             then has_perm('view_mrequests') or (has_perm('mprice') and r.status in ('submitted', 'returned', 'fin_approved'))
                  or (has_perm('mprop') and r.status = 'priced') or (has_perm('mgm') and r.status = 'prop_approved')
                  or (has_perm('mfinance') and r.status = 'gm_approved')
             else has_perm('view_requests') or (has_perm('price') and r.status in ('submitted', 'returned', 'fin_approved'))
                  or (has_perm('gm') and r.status = 'priced') or (has_perm('finance') and r.status = 'gm_approved') end
       and (p_from is null or (r.created_at at time zone 'Asia/Kuwait')::date >= p_from)
       and (p_to is null or (r.created_at at time zone 'Asia/Kuwait')::date <= p_to)
       and ask_match(concat_ws(' ', b.name_ar, w.name_ar, b.area), p_plot)
       and (nullif(btrim(p_number), '') is null or r.number ilike '%' || btrim(p_number))
       and (p_kind is null or (p_kind = 'maintenance') = (r.request_type is not distinct from 'maintenance'))
       and (nullif(btrim(p_item), '') is null or exists (select 1 from purchase_request_lines l join items i on i.id = l.item_id
                                                   where l.request_id = r.id and ask_match(i.name_ar, p_item)))
  ), f as (
    select r.*, open and (needed_by < ask_today() or since < now() - interval '1 day') as late from r
  ), k as (select * from f where (p_open is not true or open) and (p_late is not true or late))
  select jsonb_strip_nulls(jsonb_build_object(
    'count', (select count(*) from k), 'open_count', (select count(*) from k where open), 'late_count', (select count(*) from k where late),
    'late_means', 'open and (needed_by has passed, or waiting more than one day at the same step)',
    'plots', ask_plot_names(p_plot),
    'requests', (select jsonb_agg(jsonb_build_object('number', number,
        'link', case when maint then '#/mrequests/' else '#/requests/' end || id, 'kind', case when maint then 'maintenance' else 'contracting' end,
        'status', status, 'created', created, 'needed_by', needed_by, 'late', late,
        'waiting_days', case when open then floor(extract(epoch from now() - since) / 86400) end,
        'plot', plot, 'apartment', unit_no, 'requester', requester,
        'items', (select left(string_agg(i.name_ar || ' × ' || trim_scale(l.quantity) || ' ' || coalesce(l.unit, i.unit, ''), '، '), 200)
                    from purchase_request_lines l join items i on i.id = l.item_id where l.request_id = t.id),
        'value_kwd', case when money then (select nullif(round(sum(l.quantity * l.unit_price) - t.discount, 3), 0)
                                             from purchase_request_lines l where l.request_id = t.id) end)
        order by late desc, open desc, created desc, id desc)
        from (select * from k order by late desc, open desc, created desc, id desc limit 25) t))) into res;
  return res;
end $$;

-- ---------- المخزون ----------
create or replace function public.ask_stock(p_item text default null, p_warehouse text default null, p_low boolean default null)
returns jsonb language plpgsql stable set search_path = public as $$
declare res jsonb;
begin
  if not has_perm('view_stock') then return jsonb_build_object('denied', 'stock'); end if;
  with s as (
    select item_name_ar as item, unit, warehouse_name_ar as warehouse, quantity, reorder_level, stock_value,
           quantity <= reorder_level and reorder_level > 0 as low
      from v_stock where ask_match(item_name_ar, p_item) and ask_match(warehouse_name_ar, p_warehouse)
  ), k as (select * from s where p_low is not true or low)
  select jsonb_build_object('rows_count', (select count(*) from k), 'value_kwd', coalesce((select round(sum(stock_value), 3) from k), 0),
    'stock', coalesce((select jsonb_agg(jsonb_build_object('item', item, 'unit', unit, 'warehouse', warehouse,
        'quantity', trim_scale(quantity), 'reorder_level', trim_scale(reorder_level), 'low', low) order by low desc, item)
        from (select * from k order by low desc, item limit 40) t), '[]'::jsonb)) into res;
  return res;
end $$;

-- ---------- الموردون وأرصدتهم (نفس حساب كشف حساب المورد: موجب = علينا للمورد) ----------
create or replace function public.ask_suppliers(p_name text default null)
returns jsonb language plpgsql stable set search_path = public as $$
declare res jsonb; see_info boolean := has_perm('view_suppliers'); see_bal boolean := can_supplier_balance();
begin
  if not (see_info or see_bal) then return jsonb_build_object('denied', 'suppliers'); end if;
  with s as (
    select s.*, case when see_bal then
        coalesce((select sum(coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = o.id), 0) - coalesce(o.discount, 0))
                    from purchase_orders o where o.supplier_id = s.id and o.status not in ('draft', 'cancelled')
                     and (not coalesce(o.paid, false) or o.payment_method = 'balance')), 0)
      - coalesce((select sum(l.quantity * l.unit_price) from purchase_returns r join purchase_return_lines l on l.return_id = r.id
                   where r.supplier_id = s.id), 0)
      - coalesce((select sum(case when g.kind = 'deposit' then g.amount else -g.amount end) from supplier_ledger g
                   where g.supplier_id = s.id and g.order_id is null), 0) end as due
      from suppliers s where s.active and ask_match(s.name, p_name)
  )
  select jsonb_strip_nulls(jsonb_build_object('suppliers_count', (select count(*) from s),
    'balance_hidden', case when not see_bal then true end, 'contact_hidden', case when not see_info then true end,
    'total_we_owe_kwd', case when see_bal then (select coalesce(round(sum(due) filter (where due > 0), 3), 0) from s) end,
    'suppliers', (select jsonb_agg(jsonb_build_object('name', name,
        'we_owe_kwd', case when due > 0 then round(due, 3) end, 'our_credit_kwd', case when due < 0 then round(-due, 3) end,
        'contact_person', case when see_info then nullif(contact_person, '') end, 'phone', case when see_info then nullif(phone, '') end)
        order by due desc nulls last, name)
        from (select * from s order by due desc nulls last, name limit 40) t))) into res;
  return res;
end $$;

-- ---------- القسائم ----------
create or replace function public.ask_plots(p_plot text default null)
returns jsonb language plpgsql stable set search_path = public as $$
declare res jsonb; money boolean := ask_sees_orders();
begin
  if not has_perm('view_buildings') then return jsonb_build_object('denied', 'plots'); end if;
  with sp as (select warehouse_id, sum(spent) as spent, sum(orders) as orders from plot_spending() group by warehouse_id)
  select jsonb_strip_nulls(jsonb_build_object('names', ask_plot_names(p_plot),
    'plots', (select jsonb_agg(jsonb_build_object('name', b.name_ar, 'code', b.code, 'area', b.area, 'status', b.status, 'client', b.client_name,
        'guard', b.engineer, 'guard_phone', b.guard_phone,
        'apartments', (select count(*) from building_units u where u.building_id = b.id),
        'total_spent_kwd', case when money then coalesce(round(sp.spent, 3), 0) end, 'orders', case when money then coalesce(sp.orders, 0) end,
        'budget_kwd', case when money then g.amount end, 'budget_left_kwd', case when money then round(g.amount - coalesce(sp.spent, 0), 3) end)
        order by b.id)
      from buildings b left join sp on sp.warehouse_id = b.warehouse_id left join building_budgets g on g.building_id = b.id
     where b.active and ask_match(concat_ws(' ', b.name_ar, b.area), p_plot)))) into res;
  return res;
end $$;

-- ---------- عدد أسئلة كل مستخدم في اليوم (حد يحمي الرصيد) ----------
create table if not exists public.ask_usage (
  user_id  uuid not null references public.profiles(id) on delete cascade,
  day      date not null,
  n        int  not null default 0,
  primary key (user_id, day)
);
alter table public.ask_usage enable row level security;
revoke all on public.ask_usage from anon, authenticated;

-- يحجز سؤالاً واحداً؛ يرجع false إذا وصل المستخدم حدّه اليوم
create or replace function public.ask_take(p_uid uuid, p_limit int)
returns boolean language plpgsql security definer set search_path = public as $$
declare v int;
begin
  insert into ask_usage as a (user_id, day, n) values (p_uid, ask_today(), 1)
  on conflict (user_id, day) do update set n = a.n + 1 where a.n < p_limit
  returning n into v;
  return v is not null;
end $$;

do $$ declare f text; begin
  foreach f in array array['ask_match(text, text)', 'ask_today()', 'ask_sees_orders()', 'ask_plot_names(text)',
    'ask_orders(date, date, text, text, text, text, text, boolean, boolean, text)', 'ask_prices(text)',
    'ask_requests(date, date, text, text, text, text, boolean, boolean)', 'ask_stock(text, text, boolean)',
    'ask_suppliers(text)', 'ask_plots(text)'] loop
    execute 'revoke execute on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;
revoke execute on function public.ask_take(uuid, int) from public, anon, authenticated;
grant execute on function public.ask_take(uuid, int) to service_role;
