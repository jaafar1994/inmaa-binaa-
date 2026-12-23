-- =====================================================================
--  تقرير «مصروف القسائم» بصلاحية مستقلة (view_rep_plots)
--  مجاميع كل قسيمة فقط: صيانة، ومقاولات، ومرتجع. بدون موردين ولا أسعار مواد ولا أرقام أوامر،
--  ولا يفتح أوامر الشراء ولا أي تقرير آخر (لا يدخل في can_read_po).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد maintenance_price_hide.sql
-- =====================================================================
create or replace function public.plot_spending_report(p_from date default null, p_to date default null)
returns table (warehouse_id bigint, orders bigint, maintenance numeric, contracting numeric, untyped numeric, returned numeric)
language sql stable security definer set search_path = public as $$
  with ok as (
    select b.warehouse_id as wid from buildings b
     where has_perm('view_reports') and has_perm('view_rep_plots') and not mprice_hidden() and wh_ok(b.warehouse_id)
  ), o as (
    select x.warehouse_id as wid, x.request_type as rt,
           coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = x.id), 0) - coalesce(x.discount, 0) as v
      from purchase_orders x
     where x.warehouse_id in (select wid from ok) and x.status not in ('draft', 'cancelled')
       and (p_from is null or x.order_date >= p_from) and (p_to is null or x.order_date <= p_to)
  ), r as (
    select x.warehouse_id as wid, sum(l.quantity * l.unit_price) as v
      from purchase_returns x join purchase_return_lines l on l.return_id = x.id
     where x.warehouse_id in (select wid from ok)
       and (p_from is null or x.return_date >= p_from) and (p_to is null or x.return_date <= p_to)
     group by x.warehouse_id
  ), s as (
    select wid, count(*) as n, coalesce(sum(v) filter (where rt = 'maintenance'), 0) as m,
           coalesce(sum(v) filter (where rt = 'contracting'), 0) as c, coalesce(sum(v) filter (where rt is null), 0) as u
      from o group by wid
  )
  select ok.wid, coalesce(s.n, 0), coalesce(s.m, 0), coalesce(s.c, 0), coalesce(s.u, 0), coalesce(r.v, 0)
    from ok left join s on s.wid = ok.wid left join r on r.wid = ok.wid
   where s.wid is not null or r.wid is not null
$$;
revoke execute on function public.plot_spending_report(date, date) from public, anon;
grant execute on function public.plot_spending_report(date, date) to authenticated;
