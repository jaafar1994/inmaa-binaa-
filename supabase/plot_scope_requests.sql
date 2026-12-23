-- =====================================================================
--  الحساب المربوط بقسائم (مثل مسؤول العقار): الإضافة والتعديل لقسائمه فقط
--  • طلب الشراء (صيانة أو مقاولات): لا يُقدَّم ولا يُنقل إلا لمخزن قسيمة من قسائمه.
--    كان هذا الشرط موجوداً في building_scope.sql وسقط عند إضافة المسودات.
--  • طلب عرض السعر: لا يُنقل بالتعديل إلى قسيمة ليست له.
--  • الإشعارات: لا تصله إشعارات طلبات الصيانة لغير قسائمه (مطابقة للدالة المنشورة).
--  • سجل طلبات الصنف للوحدة: لقسائمه فقط.
--  الحساب غير المربوط بقسائم لا يتأثر. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check ((public.pr_perm(request_type, 'pr') or public.has_perm('pr_store'))
              and status::text in ('submitted', 'draft') and requested_by = auth.uid() and public.wh_ok(warehouse_id));

drop policy if exists "pr_update" on public.purchase_requests;
create policy "pr_update" on public.purchase_requests for update to authenticated
  using (public.can_edit_pr(id)) with check (public.wh_ok(warehouse_id));

drop policy if exists "rfq_update" on public.rfqs;
create policy "rfq_update" on public.rfqs for update to authenticated
  using (public.pr_perm(request_type, 'rfq') or public.rfq_owner_can_edit(id))
  with check ((public.pr_perm(request_type, 'rfq') or public.pr_perm(request_type, 'pr')) and public.wh_ok(warehouse_id));

create or replace function public.unit_item_history(
  p_unit bigint, p_items bigint[], p_days int default 90,
  p_skip_pr bigint default null, p_skip_po bigint default null)
returns table (kind text, doc_id bigint, number text, doc_date date, item_id bigint, quantity numeric)
language sql stable security definer set search_path = public as $$
  select * from (
    -- open / approved requests (an ordered request is covered by its order)
    select 'pr'::text, r.id, r.number, r.created_at::date, l.item_id, sum(l.quantity)
    from purchase_requests r join purchase_request_lines l on l.request_id = r.id
    where public.my_role() is not null
      and public.wh_ok(r.warehouse_id)
      and r.unit_id = p_unit and l.item_id = any (p_items)
      and r.status::text not in ('rejected', 'cancelled', 'ordered', 'draft')
      and r.created_at >= now() - make_interval(days => greatest(coalesce(p_days, 90), 1))
      and r.id is distinct from p_skip_pr
    group by r.id, r.number, r.created_at, l.item_id
    union all
    -- purchase orders (direct or from a request)
    select 'po'::text, o.id, o.number, o.order_date, l.item_id, sum(l.quantity)
    from purchase_orders o join purchase_order_lines l on l.order_id = o.id
    where public.my_role() is not null
      and public.wh_ok(o.warehouse_id)
      and o.unit_id = p_unit and l.item_id = any (p_items)
      and o.status::text <> 'cancelled'
      and o.order_date >= current_date - greatest(coalesce(p_days, 90), 1)
      and o.id is distinct from p_skip_po
      and (p_skip_pr is null or o.request_id is distinct from p_skip_pr)
    group by o.id, o.number, o.order_date, l.item_id
  ) h
  order by 4 desc;
$$;
revoke execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) from anon, public;
grant execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) to authenticated;

create or replace function public.notification_scope()
returns trigger language plpgsql security definer set search_path = public as $$
declare doc_id bigint; wh bigint; found_doc boolean := true;
begin
  if public.user_buildings(new.user_id) is null or new.link is null then return new; end if;
  if new.link like '#/reports/low%' then return null; end if;  -- حد الطلب يخص المخزون كله
  doc_id := nullif(substring(new.link from '^#/(?:m?requests|orders|rfq)/(\d+)'), '')::bigint;
  if doc_id is null then return new; end if;
  if new.link ~ '^#/m?requests/' then
    select warehouse_id into wh from purchase_requests where id = doc_id and requested_by is distinct from new.user_id;
    found_doc := found;
  elsif new.link like '#/orders/%' then
    select warehouse_id into wh from purchase_orders where id = doc_id;
    found_doc := found;
  else
    select warehouse_id into wh from rfqs where id = doc_id and created_by is distinct from new.user_id;
    found_doc := found;
  end if;
  if found_doc and not public.user_wh_ok(new.user_id, wh) then return null; end if;
  return new;
end $$;
