-- =====================================================================
--  صلاحية «المورد وتفاصيل أوامر الشراء في التقارير» (view_po_details)
--  • الافتراضي: مسموح للجميع كما كان. إذا أوقفها المدير عن حساب، فتقريرا «الاستهلاك حسب القسيمة»
--    و«تقرير الوحدات» لا يفتحان له جدول أوامر الشراء: تصله المجاميع، وأوامر الصيانة بلا مورد،
--    ولا تصله أرقام أوامر المقاولات ولا مورّدوها، ولا اسم المورد في سجل الأسعار.
--  • من له صفحة أوامر الشراء أو التسعير أو حسابات الموردين لا يتأثر، لأن عمله يحتاجها.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد plot_spending_report.sql
-- =====================================================================
create or replace function public.can_read_po()
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (
       has_perm('view_orders') or has_perm('price') or has_perm('mprice') or can_supplier_balance()
    or (has_perm('view_reports') and has_perm('view_po_details') and (
            has_perm('view_rep_item') or has_perm('view_rep_consumption') or has_perm('view_rep_units')
         or has_perm('view_rep_purchases') or has_perm('view_rep_payments') or has_perm('view_rep_returns')
         or has_perm('view_rep_transport') or has_perm('view_rep_monthly'))))
$$;
revoke execute on function public.can_read_po() from public, anon;
grant execute on function public.can_read_po() to authenticated;

create or replace function public.po_details_hidden()
returns boolean language sql stable security definer set search_path = public as $$
  select not (has_perm('view_po_details') or has_perm('view_orders') or has_perm('price') or has_perm('mprice') or can_supplier_balance())
$$;
revoke execute on function public.po_details_hidden() from public, anon;
grant execute on function public.po_details_hidden() to authenticated;

-- المواد المسلّمة مباشرة للقسائم: كميات وقيم لكل صنف، بدون رقم الأمر ولا المورد
-- (نفس حساب directDeliveries في js/app.js)
create or replace function public.report_direct_deliveries(p_from date, p_to date, p_wh bigint[])
returns table (warehouse_id bigint, unit_id bigint, item_id bigint, sup numeric, "supVal" numeric, ret numeric, "retVal" numeric)
language sql stable security definer set search_path = public as $$
  with ok as (
    select w as wid from unnest(p_wh) w
     where has_perm('view_reports') and (has_perm('view_rep_consumption') or has_perm('view_rep_units'))
       and not mprice_hidden() and wh_ok(w)
  ), o as (
    select x.id, x.warehouse_id as wid, x.unit_id as uid, coalesce(x.discount, 0) as disc,
           (select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = x.id) as gross
      from purchase_orders x
     where x.direct_unit and x.status not in ('draft', 'cancelled') and x.warehouse_id in (select wid from ok)
       and (p_from is null or coalesce(x.received_date, x.order_date) >= p_from)
       and (p_to is null or coalesce(x.received_date, x.order_date) <= p_to)
  ), a as (
    select o.wid, o.uid, l.item_id as iid, l.received_qty as s,
           l.received_qty * l.unit_price * case when coalesce(o.gross, 0) = 0 then 1 else (o.gross - o.disc) / o.gross end as sv, 0::numeric as r, 0::numeric as rv
      from o join purchase_order_lines l on l.order_id = o.id where coalesce(l.received_qty, 0) <> 0
    union all
    select x.warehouse_id, p.unit_id, l.item_id, 0, 0, l.quantity, l.quantity * l.unit_price
      from purchase_returns x join purchase_orders p on p.id = x.order_id and p.direct_unit
      join purchase_return_lines l on l.return_id = x.id
     where x.warehouse_id in (select wid from ok)
       and (p_from is null or x.return_date >= p_from) and (p_to is null or x.return_date <= p_to)
  )
  select wid, uid, iid, sum(s), sum(sv), sum(r), sum(rv) from a group by wid, uid, iid
$$;
revoke execute on function public.report_direct_deliveries(date, date, bigint[]) from public, anon;
grant execute on function public.report_direct_deliveries(date, date, bigint[]) to authenticated;

-- أوامر قسيمة لتقرير الوحدات: أوامر الصيانة سطراً سطراً بلا مورد، والباقي عدد ومجموع لكل وحدة
create or replace function public.report_unit_orders(p_wh bigint, p_from date, p_to date)
returns table (unit_id bigint, request_type text, number text, order_date date, status text, n bigint, total numeric)
language sql stable security definer set search_path = public as $$
  with o as (
    select x.unit_id as uid, x.request_type as rt, x.number as num, x.order_date as d, x.status::text as st,
           coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = x.id), 0) - coalesce(x.discount, 0) as v
      from purchase_orders x
     where has_perm('view_reports') and has_perm('view_rep_units') and not mprice_hidden() and wh_ok(p_wh)
       and x.warehouse_id = p_wh and x.status not in ('draft', 'cancelled')
       and (p_from is null or x.order_date >= p_from) and (p_to is null or x.order_date <= p_to)
  )
  select uid, rt, num, d, st, 1::bigint, v from o where rt = 'maintenance'
  union all
  select uid, rt, null, null, null, count(*), sum(v) from o where rt is distinct from 'maintenance' group by uid, rt
$$;
revoke execute on function public.report_unit_orders(bigint, date, date) from public, anon;
grant execute on function public.report_unit_orders(bigint, date, date) to authenticated;

-- أماكن أخرى يُعرف منها المورد أو رقم أمر المقاولات
do $$
declare d text;
begin
  d := pg_get_functiondef('public.item_price_stats()'::regprocedure);
  if position('po_details_hidden' in d) = 0 then
    if position('o.number, s.name as supplier_name' in d) = 0 then raise exception 'item_price_stats: unexpected definition'; end if;
    execute replace(d, 'o.number, s.name as supplier_name',
      'case when not po_details_hidden() then o.number end as number, case when not po_details_hidden() then s.name end as supplier_name');
  end if;
  d := pg_get_functiondef('public.unit_item_history(bigint,bigint[],integer,bigint,bigint)'::regprocedure);
  if position('po_details_hidden' in d) = 0 then
    if position('and o.unit_id = p_unit' in d) = 0 then raise exception 'unit_item_history: unexpected definition'; end if;
    execute replace(d, 'and o.unit_id = p_unit', 'and (o.request_type = ''maintenance'' or not public.po_details_hidden()) and o.unit_id = p_unit');
  end if;
end $$;
drop policy if exists "si_read" on public.supplier_items;
create policy "si_read" on public.supplier_items for select to authenticated
  using (public.my_role() is not null and not (select public.mprice_hidden()) and not (select public.po_details_hidden()));
