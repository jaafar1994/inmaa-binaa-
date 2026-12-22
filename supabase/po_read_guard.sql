-- =====================================================================
--  منع قراءة أوامر الشراء وملفاتها من قاعدة البيانات لمن أُخفيت عنه
--  • كان إخفاء صفحة أوامر الشراء يخفيها من الشاشة فقط؛ الآن تمنعها قاعدة البيانات أيضاً:
--    الأوامر وبنودها والمرتجعات وملفات الفواتير وإثباتات الدفع.
--  • يقرأها: من له صفحة أوامر الشراء، أو عمله يحتاجها (التسعير، إصدار الأوامر، حسابات
--    الموردين)، أو أُعطي تقريراً مبنياً عليها.
--  • مقدم الطلب يبقى يفتح ملفات طلبه هو، كما في صفحة طلبه.
--  • دوال ربط GRG والتنبيهات والميزانية والنسخ الاحتياطي لا تتأثر.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.can_read_po()
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (
       has_perm('view_orders') or has_perm('price') or has_perm('mprice') or can_supplier_balance()
    or (has_perm('view_reports') and (
            has_perm('view_rep_item') or has_perm('view_rep_consumption') or has_perm('view_rep_units')
         or has_perm('view_rep_purchases') or has_perm('view_rep_payments') or has_perm('view_rep_returns')
         or has_perm('view_rep_transport') or has_perm('view_rep_monthly'))))
$$;
revoke execute on function public.can_read_po() from public, anon;
grant execute on function public.can_read_po() to authenticated;

drop policy if exists "read_all" on public.purchase_orders;
create policy "read_all" on public.purchase_orders for select to authenticated
  using ((select public.can_read_po()) and public.wh_ok(warehouse_id));
drop policy if exists "read_all" on public.purchase_returns;
create policy "read_all" on public.purchase_returns for select to authenticated
  using ((select public.can_read_po()) and public.wh_ok(warehouse_id));
-- البنود (purchase_order_lines, purchase_return_lines) تتبع الأمر والمرتجع في قواعدها الحالية

-- هل الملف مرفق بطلب شراء يحق للحساب رؤيته؟ (نفس شرط رؤية الطلب)
create or replace function public.pr_file_ok(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from purchase_requests r
     where (r.invoice_path = p_name or r.proof_path = p_name
            or r.invoice_files @> jsonb_build_array(jsonb_build_object('path', p_name))
            or r.proof_files @> jsonb_build_array(jsonb_build_object('path', p_name)))
       and can_see_pr(r.requested_by, r.request_type)
       and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())
       and (r.status::text <> 'draft' or r.requested_by = auth.uid()))
$$;
revoke execute on function public.pr_file_ok(text) from public, anon;
grant execute on function public.pr_file_ok(text) to authenticated;

drop policy if exists "invoices_read" on storage.objects;
create policy "invoices_read" on storage.objects for select to authenticated
  using (bucket_id = 'invoices' and public.my_role() is not null and case
    when name like 'proof/sup/%' then public.can_supplier_balance()
    when name like 'po/%' or name like 'po\_pdf/%' or name like 'pr/%' or name like 'proof/%'
      then (select public.can_read_po()) or public.pr_file_ok(name)
    else true end);

-- أسعار الشراء لكل صنف (آخر/أعلى/أقل/متوسط) تبقى تظهر في صفحة الأصناف والتسعير كما كانت
create or replace function public.item_price_stats()
returns table (item_id bigint, purchases bigint, last_price numeric, last_date date, last_supplier text, last_po text,
               max_price numeric, min_price numeric, avg_price numeric)
language sql stable security definer set search_path = public as $$
  with p as (
    select l.item_id, l.unit_price, o.order_date, o.created_at, o.number, s.name as supplier_name
      from purchase_order_lines l
      join purchase_orders o on o.id = l.order_id
      left join suppliers s on s.id = o.supplier_id
     where my_role() is not null and wh_ok(o.warehouse_id)
       and o.status not in ('draft', 'cancelled') and l.unit_price > 0)
  select p.item_id, count(*),
         (array_agg(p.unit_price order by p.order_date desc, p.created_at desc))[1],
         (array_agg(p.order_date order by p.order_date desc, p.created_at desc))[1],
         (array_agg(p.supplier_name order by p.order_date desc, p.created_at desc))[1],
         (array_agg(p.number order by p.order_date desc, p.created_at desc))[1],
         max(p.unit_price), min(p.unit_price), round(avg(p.unit_price), 3)
    from p group by p.item_id
$$;
revoke execute on function public.item_price_stats() from public, anon;
grant execute on function public.item_price_stats() to authenticated;
create or replace view public.v_item_price_stats with (security_invoker = true) as
  select item_id, purchases, last_price, last_date, last_supplier, last_po, max_price, min_price, avg_price
    from public.item_price_stats();

-- مجموع مصروف القسائم ووحداتها لصفحة القسائم: مجاميع فقط بدون تفاصيل الأوامر
create or replace function public.plot_spending()
returns table (warehouse_id bigint, unit_id bigint, orders bigint, spent numeric)
language sql stable security definer set search_path = public as $$
  select o.warehouse_id, o.unit_id, count(*),
         sum(coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = o.id), 0) - coalesce(o.discount, 0))
    from purchase_orders o
   where (has_perm('view_buildings') or can_read_po()) and wh_ok(o.warehouse_id) and o.status not in ('draft', 'cancelled')
   group by o.warehouse_id, o.unit_id
$$;
revoke execute on function public.plot_spending() from public, anon;
grant execute on function public.plot_spending() to authenticated;
