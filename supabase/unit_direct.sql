-- =====================================================================
--  فصل طلبات الوحدات عن طلبات المخزن
--  في مرحلة التسعير يحدد مدير المشتريات وجهة الطلب داخل القسيمة:
--    direct_unit = false : لمخزن القسيمة (يُخزَّن عند الاستلام كما كان)
--    direct_unit = true  : لوحدة في القسيمة بدون تخزين؛ عند الاستلام يُسجَّل
--                          الاستلام ثم يُصرف فوراً للوحدة، فلا يتغير رصيد المخزن
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists direct_unit boolean not null default false;
alter table public.purchase_orders   add column if not exists direct_unit boolean not null default false;

-- الطلب المباشر للوحدة يحتاج وحدة؛ وأمر الشراء يرث الوجهة من طلب الشراء
create or replace function public.direct_unit_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'purchase_orders' and tg_op = 'INSERT' then
    if new.request_id is not null then
      select coalesce(new.unit_id, r.unit_id), new.direct_unit or r.direct_unit
        into new.unit_id, new.direct_unit
        from purchase_requests r where r.id = new.request_id;
    end if;
  end if;
  if new.direct_unit and new.unit_id is null then raise exception 'DIRECT_NEEDS_UNIT'; end if;
  return new;
end $$;
revoke execute on function public.direct_unit_check() from anon, public, authenticated;
drop trigger if exists trg_direct_unit_pr on public.purchase_requests;
create trigger trg_direct_unit_pr before insert or update on public.purchase_requests
  for each row execute function public.direct_unit_check();
drop trigger if exists trg_direct_unit_po on public.purchase_orders;
create trigger trg_direct_unit_po before insert or update on public.purchase_orders
  for each row execute function public.direct_unit_check();

-- الاستلام: إذا كان أمر الشراء لوحدة، يُصرف المستلم فوراً لتلك الوحدة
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

  if po.direct_unit and po.unit_id is not null then
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note, unit_id)
    values ('issue', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po_unit', po.id, coalesce(p_note, po.number), po.unit_id);
  end if;

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

-- حذف أمر الشراء (المدير): يحذف أيضاً حركات الصرف التلقائي للوحدة
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type in ('po', 'po_return', 'po_unit') and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id;

  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'fin_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'fin_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;
