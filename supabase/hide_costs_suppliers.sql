-- =====================================================================
--  إخفاء السعر والتكلفة والموردين عمّن أُوقفت عنه
--  1) «يطلب عروض أسعار» (mrfq) لم تعد تُظهر السعر والمورد في طلبات الصيانة. صاحبها يختار الموردين ويرسل لهم، ولا يصله السعر.
--  2) تكلفة الصنف وقيمة المخزون لا تصلان لمن أُخفي عنه السعر (mprice_hidden).
--     عمود items.unit_cost لا يُقرأ من الجدول مباشرة، بل من item_costs().
--     أي عمود جديد في items يحتاج: grant select (العمود) on public.items to authenticated;
--  3) الموردون: يقرؤهم من يحتاجهم في عمله فقط، وغيره يرى المورد المكتوب في مستند يراه.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد perm_split.sql
--  يُنشر الموقع الجديد قبل القسم الأخير (سحب قراءة العمود)
-- =====================================================================

-- 1) السعر والمورد في طلبات الصيانة
create or replace function public.user_mprice_hidden(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from unnest(array['view_mprices', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final', 'minvoice', 'mpay']) k
                      where user_perm(p_uid, k))
$$;
revoke execute on function public.user_mprice_hidden(uuid) from public, anon, authenticated;

drop policy if exists "rfq_read" on public.rfq_suppliers;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id
    and (public.pr_perm(r.request_type, 'rfq') or (public.can_see_pr(r.created_by, r.request_type)
         and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))))));

-- عروض الأسعار نفسها: لا تُقرأ ولا تُكتب لمن أُخفي عنه السعر
drop policy if exists "rfq_write" on public.rfq_quotes;
create policy "rfq_write" on public.rfq_quotes for all to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id where s.id = rfq_supplier_id
    and public.rfq_can(s.rfq_id) and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))))
  with check (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id where s.id = rfq_supplier_id
    and public.rfq_can(s.rfq_id) and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))));

-- 2) تكلفة الأصناف
create or replace function public.item_costs()
returns table (item_id bigint, unit_cost numeric) language sql stable security definer set search_path = public as $$
  select i.id, i.unit_cost from items i where my_role() is not null and not mprice_hidden()
$$;
revoke execute on function public.item_costs() from public, anon;
grant execute on function public.item_costs() to authenticated;

create or replace view public.v_stock with (security_invoker = true) as
  select s.item_id, s.warehouse_id, s.quantity, s.updated_at, i.sku, i.name_ar as item_name_ar, i.name_en as item_name_en,
         i.unit, i.reorder_level, c2.unit_cost::numeric(14,3) as unit_cost, w.code as warehouse_code, w.name_ar as warehouse_name_ar, w.name_en as warehouse_name_en,
         c.name_ar as category_name_ar, c.name_en as category_name_en, s.quantity * c2.unit_cost as stock_value,
         w.kind as warehouse_kind, b.id as building_id
    from public.stock s
    join public.items i on i.id = s.item_id
    join public.warehouses w on w.id = s.warehouse_id
    left join public.item_costs() c2 on c2.item_id = i.id
    left join public.buildings b on b.warehouse_id = w.id
    left join public.categories c on c.id = i.category_id;

create or replace view public.v_building_summary with (security_invoker = true) as
  select b.id as building_id, coalesce(sum(s.quantity * c.unit_cost), 0) as stock_value,
         count(*) filter (where s.quantity > 0) as item_count
    from public.buildings b
    left join public.stock s on s.warehouse_id = b.warehouse_id
    left join public.item_costs() c on c.item_id = s.item_id
   group by b.id;

create or replace view public.v_item_totals with (security_invoker = true) as
  select i.id as item_id, i.sku, i.name_ar, i.name_en, i.unit, i.reorder_level, c.unit_cost::numeric(14,3) as unit_cost, i.active,
         coalesce(sum(s.quantity), 0) as total_qty, coalesce(sum(s.quantity), 0) * c.unit_cost as total_value,
         coalesce(sum(s.quantity), 0) <= i.reorder_level as below_reorder
    from public.items i
    left join public.stock s on s.item_id = i.id
    left join public.item_costs() c on c.item_id = i.id
   group by i.id, c.unit_cost;

-- استيراد الأصناف من Excel: يضيف الجديد ويعدّل الموجود بصلاحيات صاحب الحساب
create or replace function public.items_import(p_rows jsonb)
returns void language plpgsql security invoker set search_path = public as $$
begin
  update items i set name_ar = x.name_ar, name_en = x.name_en, category_id = x.category_id, unit = x.unit,
         reorder_level = x.reorder_level, active = x.active
    from jsonb_to_recordset(p_rows) as x(sku text, name_ar text, name_en text, category_id bigint, unit text, reorder_level numeric, active boolean)
   where i.sku = x.sku;
  -- بدون خانة التكلفة في السطر تبقى تكلفة الصنف كما هي
  update items i set unit_cost = x.unit_cost
    from jsonb_to_recordset(p_rows) as x(sku text, unit_cost numeric)
   where i.sku = x.sku and x.unit_cost is not null;
  insert into items (sku, name_ar, name_en, category_id, unit, reorder_level, unit_cost, active)
  select x.sku, x.name_ar, x.name_en, x.category_id, x.unit, x.reorder_level, coalesce(x.unit_cost, 0), x.active
    from jsonb_to_recordset(p_rows) as x(sku text, name_ar text, name_en text, category_id bigint, unit text, reorder_level numeric, unit_cost numeric, active boolean)
   where not exists (select 1 from items i where i.sku = x.sku);
end $$;
revoke execute on function public.items_import(jsonb) from public, anon;
grant execute on function public.items_import(jsonb) to authenticated;

-- 3) الموردون
create or replace function public.supplier_reader()
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (can_read_po() or exists (select 1 from unnest(array['view_suppliers', 'suppliers', 'suppliers_edit',
    'del_suppliers', 'sup_pay', 'po_edit', 'rfq', 'mrfq', 'warranty_add', 'warranty_edit']) k where has_perm(k)))
$$;
revoke execute on function public.supplier_reader() from public, anon;
grant execute on function public.supplier_reader() to authenticated;

drop policy if exists "read_all" on public.suppliers;
create policy "read_all" on public.suppliers for select to authenticated
  using ((select public.supplier_reader()) or ((select public.my_role()) is not null and (
       id in (select r.supplier_id from public.purchase_requests r)
    or id in (select l.supplier_id from public.purchase_request_lines l)
    or id in (select w.supplier_id from public.unit_warranties w))));

-- 4) سحب قراءة عمود التكلفة من الجدول (بعد نشر الموقع الجديد)
do $$
declare cols text;
begin
  select string_agg(quote_ident(attname), ', ' order by attnum) into cols from pg_attribute
   where attrelid = 'public.items'::regclass and attnum > 0 and not attisdropped and attname <> 'unit_cost';
  revoke select on public.items from anon, authenticated;
  execute format('grant select (%s) on public.items to authenticated', cols);
end $$;

notify pgrst, 'reload schema';
