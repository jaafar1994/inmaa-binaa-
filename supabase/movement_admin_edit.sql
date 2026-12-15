-- =====================================================================
--  تعديل وحذف حركات المخزن — مدير النظام فقط
--  التعديل: الكمية، وسعر الوحدة، والملاحظة، والتاريخ (الصنف والمخزن ثابتان).
--  الرصيد يُعاد حسابه تلقائياً ولا يصبح سالباً.
--  التحويل بين المخازن يُعدَّل أو يُحذف بطرفيه (الصادر والوارد) معاً.
--  استلام أمر الشراء: تُحدَّث الكمية المستلمة في بند أمر الشراء وحالته.
--  مرتجع المورد لا يُعدَّل من هنا لأنه مرتبط بفاتورة المرتجع.
--  لا يحذف أي بيانات عند تشغيله، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- تغيير رصيد صنف في مخزن بمقدار delta مع منع الرصيد السالب
create or replace function public._mv_shift_stock(p_item bigint, p_wh bigint, p_delta numeric)
returns void language plpgsql security definer set search_path = public as $$
declare cur numeric;
begin
  if coalesce(p_delta, 0) = 0 then return; end if;
  insert into stock (item_id, warehouse_id, quantity) values (p_item, p_wh, 0)
  on conflict (item_id, warehouse_id) do nothing;
  select quantity into cur from stock where item_id = p_item and warehouse_id = p_wh for update;
  if cur + p_delta < 0 then raise exception 'INSUFFICIENT_STOCK'; end if;
  update stock set quantity = cur + p_delta, updated_at = now() where item_id = p_item and warehouse_id = p_wh;
end $$;
revoke execute on function public._mv_shift_stock(bigint, bigint, numeric) from anon, public, authenticated;

-- تعديل الكمية المستلمة لصنف في أمر شراء بمقدار delta (للحركات المرتبطة بالاستلام)
create or replace function public._mv_po_received(p_po bigint, p_item bigint, p_delta numeric)
returns void language plpgsql security definer set search_path = public as $$
declare l record; left_ numeric := p_delta; step numeric; ret numeric;
begin
  if coalesce(p_delta, 0) = 0 or not exists (select 1 from purchase_orders where id = p_po) then return; end if;
  if p_delta > 0 then
    for l in select * from purchase_order_lines where order_id = p_po and item_id = p_item order by id for update loop
      step := least(left_, l.quantity - l.received_qty);
      if step > 0 then
        update purchase_order_lines set received_qty = received_qty + step where id = l.id;
        left_ := left_ - step;
      end if;
      exit when left_ <= 0;
    end loop;
    if left_ > 0 then raise exception 'OVER_RECEIPT'; end if;
  else
    left_ := -p_delta;
    for l in select * from purchase_order_lines where order_id = p_po and item_id = p_item order by id desc for update loop
      select coalesce(sum(quantity), 0) into ret from purchase_return_lines where po_line_id = l.id;
      step := least(left_, l.received_qty - ret);
      if step > 0 then
        update purchase_order_lines set received_qty = received_qty - step where id = l.id;
        left_ := left_ - step;
      end if;
      exit when left_ <= 0;
    end loop;
    if left_ > 0 then raise exception 'MV_BELOW_RETURNED'; end if;
  end if;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = p_po and received_qty < quantity) then 'received'::po_status
         when exists (select 1 from purchase_order_lines where order_id = p_po and received_qty > 0) then 'partially_received'::po_status
         else 'approved'::po_status end
  where id = p_po and status in ('approved', 'sent', 'partially_received', 'received');
end $$;
revoke execute on function public._mv_po_received(bigint, bigint, numeric) from anon, public, authenticated;

-- تعديل حركة
create or replace function public.admin_update_movement(p_id bigint, p_qty numeric, p_unit_cost numeric default null,
                                                        p_note text default null, p_date timestamptz default null)
returns void language plpgsql security definer set search_path = public as $$
declare m record; r record; new_q numeric;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into m from stock_movements where id = p_id for update;
  if not found then raise exception 'MV_NOT_FOUND'; end if;
  if m.ref_type = 'po_return' then raise exception 'MV_LINKED_RETURN'; end if;
  if p_qty is null or p_qty = 0 then raise exception 'Quantity must not be zero'; end if;
  if m.movement_type <> 'adjustment' and p_qty < 0 then raise exception 'Quantity must be positive'; end if;

  for r in select * from stock_movements
            where id = p_id or (m.ref_type = 'transfer' and ref_type = 'transfer' and ref_id = m.ref_id and m.ref_id is not null)
            order by quantity desc  -- الوارد أولاً حتى لا يمنع الصادرُ الرصيدَ دون داعٍ
            for update loop
    new_q := case when r.movement_type::text in ('issue', 'transfer_out', 'return_out') then -abs(p_qty)
                  when r.movement_type = 'adjustment' then p_qty
                  else abs(p_qty) end;
    perform _mv_shift_stock(r.item_id, r.warehouse_id, new_q - r.quantity);
    if r.ref_type = 'po' and r.ref_id is not null then perform _mv_po_received(r.ref_id, r.item_id, new_q - r.quantity); end if;
    update stock_movements
       set quantity   = new_q,
           unit_cost  = case when r.id = p_id then p_unit_cost else unit_cost end,
           note       = nullif(trim(p_note), ''),
           created_at = coalesce(p_date, created_at)
     where id = r.id;
  end loop;
end $$;
revoke execute on function public.admin_update_movement(bigint, numeric, numeric, text, timestamptz) from anon, public;
grant execute on function public.admin_update_movement(bigint, numeric, numeric, text, timestamptz) to authenticated;

-- حذف حركة (ويُعكس أثرها على الرصيد)
create or replace function public.admin_delete_movement(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m record; r record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into m from stock_movements where id = p_id for update;
  if not found then raise exception 'MV_NOT_FOUND'; end if;
  if m.ref_type = 'po_return' then raise exception 'MV_LINKED_RETURN'; end if;

  for r in select * from stock_movements
            where id = p_id or (m.ref_type = 'transfer' and ref_type = 'transfer' and ref_id = m.ref_id and m.ref_id is not null)
            order by quantity asc  -- عكس الصادر أولاً (يُرجع الكمية) ثم عكس الوارد
            for update loop
    perform _mv_shift_stock(r.item_id, r.warehouse_id, -r.quantity);
    if r.ref_type = 'po' and r.ref_id is not null then perform _mv_po_received(r.ref_id, r.item_id, -r.quantity); end if;
    delete from stock_movements where id = r.id;
  end loop;
end $$;
revoke execute on function public.admin_delete_movement(bigint) from anon, public;
grant execute on function public.admin_delete_movement(bigint) to authenticated;
