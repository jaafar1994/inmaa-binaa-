-- =====================================================================
--  ربط الحساب بقسيمة (حارس / أمين مخزن القسيمة)
--  - profiles.building_ids: القسائم المسموحة للحساب (يضبطها المدير من 🔐 الصلاحيات).
--  - إذا كانت فارغة: لا تقييد (كما كان سابقاً). المدير لا يُقيَّد أبداً.
--  - إذا حُدّدت قسائم: لا يرى الحساب إلا بيانات قسائمه ومخازنها:
--    القسائم، والوحدات، والكفالات، والمخزون، والحركات، وطلبات الشراء،
--    وطلبات عرض السعر، وأوامر الشراء، ومرتجعات الشراء، والإشعارات.
--  - المخازن الرئيسية تبقى ظاهرة بالاسم فقط (للتوريد والإرجاع)، بدون أرصدتها.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

alter table public.profiles add column if not exists building_ids bigint[] not null default '{}';

-- القسائم المسموحة لمستخدم (null = بلا تقييد)
create or replace function public.user_buildings(p_uid uuid)
returns bigint[] language sql stable security definer set search_path = public as $$
  select case when p.role::text = 'admin' or coalesce(cardinality(p.building_ids), 0) = 0 then null
              else p.building_ids end
    from profiles p where p.id = p_uid
$$;
create or replace function public.my_buildings()
returns bigint[] language sql stable security definer set search_path = public as $$
  select public.user_buildings(auth.uid())
$$;

create or replace function public.user_wh_ok(p_uid uuid, p_wh bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select public.user_buildings(p_uid) is null
      or exists (select 1 from buildings b where b.warehouse_id = p_wh and b.id = any (public.user_buildings(p_uid)))
$$;
create or replace function public.bld_ok(p_building bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_buildings() is null or p_building = any (public.my_buildings())
$$;
create or replace function public.wh_ok(p_wh bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select public.user_wh_ok(auth.uid(), p_wh)
$$;
revoke execute on function public.user_buildings(uuid) from anon, public;
revoke execute on function public.user_wh_ok(uuid, bigint) from anon, public;
grant execute on function public.my_buildings(), public.bld_ok(bigint), public.wh_ok(bigint) to authenticated;

-- المدير وحده يغيّر قسائم الحساب
create or replace function public.guard_profile_role()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.role is distinct from old.role or new.active is distinct from old.active or new.perms is distinct from old.perms
      or new.building_ids is distinct from old.building_ids)
     and not has_role(array['admin']::text[]) then
    raise exception 'NOT_ALLOWED';
  end if;
  if old.id = auth.uid() and (new.role <> 'admin' or not new.active) and old.role = 'admin'
     and not exists (select 1 from profiles where role = 'admin' and active and id <> old.id) then
    raise exception 'LAST_ADMIN';
  end if;
  return new;
end $$;

-- ---------- سياسات القراءة ----------
drop policy if exists "read_all" on public.buildings;
create policy "read_all" on public.buildings for select to authenticated
  using (public.my_role() is not null and public.bld_ok(id));

drop policy if exists "read_all" on public.warehouses;
create policy "read_all" on public.warehouses for select to authenticated
  using (public.my_role() is not null and (kind <> 'site' or public.wh_ok(id)));

drop policy if exists "read_all" on public.stock;
create policy "read_all" on public.stock for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));

drop policy if exists "read_all" on public.stock_movements;
create policy "read_all" on public.stock_movements for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));

drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated
  using (public.can_see_pr(requested_by) and (public.wh_ok(warehouse_id) or requested_by = auth.uid()));
-- أسطر الطلب وسجله: تتبع الطلب نفسه (سياسة الطلب تُطبَّق داخل exists)

drop policy if exists "read_all" on public.purchase_orders;
create policy "read_all" on public.purchase_orders for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));
drop policy if exists "read_all" on public.purchase_order_lines;
create policy "read_all" on public.purchase_order_lines for select to authenticated
  using (exists (select 1 from public.purchase_orders o where o.id = purchase_order_lines.order_id));

drop policy if exists "rfq_read" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using ((public.has_perm('rfq') or public.can_see_pr(created_by)) and (public.wh_ok(warehouse_id) or created_by = auth.uid()));

drop policy if exists "read_all" on public.purchase_returns;
create policy "read_all" on public.purchase_returns for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));
drop policy if exists "read_all" on public.purchase_return_lines;
create policy "read_all" on public.purchase_return_lines for select to authenticated
  using (exists (select 1 from public.purchase_returns r where r.id = purchase_return_lines.return_id));

drop policy if exists "bu_read" on public.building_units;
create policy "bu_read" on public.building_units for select to authenticated
  using (public.my_role() is not null and public.bld_ok(building_id));
drop policy if exists "uw_read" on public.unit_warranties;
create policy "uw_read" on public.unit_warranties for select to authenticated
  using (exists (select 1 from public.building_units u where u.id = unit_warranties.unit_id));
drop policy if exists "ui_read" on public.unit_items;
create policy "ui_read" on public.unit_items for select to authenticated
  using (exists (select 1 from public.building_units u where u.id = unit_items.unit_id));

-- ---------- سياسات الإضافة ----------
drop policy if exists "movements_insert" on public.stock_movements;
create policy "movements_insert" on public.stock_movements for insert to authenticated
  with check (public.has_perm('move') and movement_type in ('receipt', 'issue', 'adjustment')
              and created_by = auth.uid() and public.wh_ok(warehouse_id));

drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check (public.has_perm('pr') and status = 'submitted' and requested_by = auth.uid() and public.wh_ok(warehouse_id));

drop policy if exists "rfq_insert" on public.rfqs;
create policy "rfq_insert" on public.rfqs for insert to authenticated
  with check ((public.has_perm('pr') or public.has_perm('rfq')) and created_by = auth.uid() and status = 'open' and public.wh_ok(warehouse_id));

-- ---------- الدوال ----------
-- التحويل: يجب أن يكون أحد الطرفين مخزن قسيمة الحساب (توريد إليها أو إرجاع منها)
create or replace function public.transfer_stock(p_item bigint, p_from bigint, p_to bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t_id bigint;
begin
  if not has_perm('move') then raise exception 'NOT_ALLOWED'; end if;
  if not (wh_ok(p_from) or wh_ok(p_to)) then raise exception 'NOT_ALLOWED'; end if;
  if p_from = p_to then raise exception 'SAME_WAREHOUSE'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, note)
  values ('transfer_out', p_item, p_from, -p_qty, 'transfer', p_note) returning id into t_id;
  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, ref_id, note)
  values ('transfer_in', p_item, p_to, p_qty, 'transfer', t_id, p_note);
  update stock_movements set ref_id = t_id where id = t_id;
end $$;

-- الاستلام: فقط أوامر شراء قسيمة الحساب
create or replace function public.receive_po_line(p_line_id bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare l record; po record; remaining numeric;
begin
  if not has_perm('receive') then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  select * into l from purchase_order_lines where id = p_line_id for update;
  if not found then raise exception 'PO line not found'; end if;
  select * into po from purchase_orders where id = l.order_id for update;
  if not wh_ok(po.warehouse_id) then raise exception 'NOT_ALLOWED'; end if;
  if po.status not in ('approved', 'sent', 'partially_received') then
    raise exception 'PO_NOT_RECEIVABLE';
  end if;

  remaining := l.quantity - l.received_qty;
  if p_qty > remaining then raise exception 'OVER_RECEIPT: remaining is %', remaining; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
  values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

-- ---------- الإشعارات: لا تصل لحساب القسيمة إلا إشعارات قسيمته ----------
create or replace function public.notification_scope()
returns trigger language plpgsql security definer set search_path = public as $$
declare doc_id bigint; wh bigint; found_doc boolean := true;
begin
  if public.user_buildings(new.user_id) is null or new.link is null then return new; end if;
  if new.link like '#/reports/low%' then return null; end if;  -- حد الطلب يخص المخزون كله
  doc_id := nullif(substring(new.link from '^#/(?:requests|orders|rfq)/(\d+)'), '')::bigint;
  if doc_id is null then return new; end if;
  if new.link like '#/requests/%' then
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
revoke execute on function public.notification_scope() from anon, public, authenticated;
drop trigger if exists trg_notification_scope on public.notifications;
create trigger trg_notification_scope before insert on public.notifications
  for each row execute function public.notification_scope();
