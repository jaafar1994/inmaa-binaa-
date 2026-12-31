-- =====================================================================
--  تصحيح بند مستلم أُدخل بالخطأ في أمر الشراء — مدير النظام فقط
--  من نافذة «تعديل (مدير النظام)»: حذف بند مستلم، أو تقليل كميته تحت المستلم، أو تغيير صنفه.
--  - لا يتم إلا بتأكيد صريح من النافذة (fix_received)، وبدونه يبقى المنع كما كان.
--  - المخزن: تُعكس كمية الاستلام الزائدة من حركاتها، ولا يصبح الرصيد سالباً.
--    الأمر المصروف مباشرة للموقع ليس له حركات، فلا يتأثر المخزن.
--  - البند الذي له فاتورة مرتجع لا يُحذف ولا يتغير صنفه، ولا تقل كميته عن المرتجع.
--  - المدفوع لا يتغير: الفرق يظهر «لنا عند المورد». والمدفوع من رصيد المورد يعود فرقه إلى الرصيد (po_balance_sync).
--  - يُكتب التصحيح في سجل طلب الشراء المرتبط، وسجل النشاط يحفظ البند قبل التصحيح وبعده.
--  لا يغيّر أي بيانات عند تشغيله، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- إلغاء استلام كمية من بند: تُعكس من حركات الاستلام (الأحدث أولاً) ثم من البند
create or replace function public._po_unreceive(p_line bigint, p_qty numeric)
returns void language plpgsql security definer set search_path = public as $$
declare l record; m record; left_ numeric := p_qty; step numeric;
begin
  if coalesce(p_qty, 0) <= 0 then return; end if;
  select * into l from purchase_order_lines where id = p_line for update;
  for m in select * from stock_movements
            where ref_type = 'po' and ref_id = l.order_id and item_id = l.item_id and movement_type = 'receipt'
              and (ref_line_id = l.id or ref_line_id is null)
            order by (ref_line_id is null), created_at desc, id desc for update loop
    exit when left_ <= 0;
    step := least(left_, m.quantity);
    perform _mv_shift_stock(m.item_id, m.warehouse_id, -step);
    if step = m.quantity then delete from stock_movements where id = m.id;
    else update stock_movements set quantity = quantity - step where id = m.id; end if;
    left_ := left_ - step;
  end loop;
  update purchase_order_lines set received_qty = received_qty - p_qty where id = p_line;
end $$;
revoke execute on function public._po_unreceive(bigint, numeric) from anon, public, authenticated;

create or replace function public.admin_update_po(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare po record; l jsonb; old record; recv numeric; tot numeric; new_status po_status; keep bigint[] := '{}';
        fix boolean := coalesce((p_head->>'fix_received')::boolean, false);
        new_item bigint; new_qty numeric; ret numeric; back numeric; log_ text[] := '{}';
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;
  if jsonb_array_length(coalesce(p_lines, '[]')) = 0 then raise exception 'NEED_LINES'; end if;
  select coalesce(sum(received_qty), 0) into recv from purchase_order_lines where order_id = p_id;
  if recv > 0 and (p_head->>'warehouse_id')::bigint is distinct from po.warehouse_id then raise exception 'PO_RECEIVED_WH'; end if;

  update purchase_orders set
    supplier_id   = (p_head->>'supplier_id')::bigint,
    warehouse_id  = (p_head->>'warehouse_id')::bigint,
    unit_id       = nullif(p_head->>'unit_id', '')::bigint,
    order_date    = (p_head->>'order_date')::date,
    expected_date = nullif(p_head->>'expected_date', '')::date,
    notes         = nullif(trim(p_head->>'notes'), '')
  where id = p_id;

  -- existing line ids that are kept
  select coalesce(array_agg((x->>'id')::bigint), '{}') into keep
    from jsonb_array_elements(p_lines) x where nullif(x->>'id', '') is not null;
  for old in select pl.*, i.sku, i.name_ar from purchase_order_lines pl join items i on i.id = pl.item_id
              where pl.order_id = p_id and pl.received_qty > 0 and not (pl.id = any(keep)) order by pl.id loop
    if not fix then raise exception 'LINE_RECEIVED'; end if;
    if exists (select 1 from purchase_return_lines where po_line_id = old.id) then raise exception 'LINE_HAS_RETURN'; end if;
    perform _po_unreceive(old.id, old.received_qty);
    log_ := log_ || format('حذف البند %s — %s (المستلم %s)', old.sku, old.name_ar, trim_scale(old.received_qty));
  end loop;
  delete from purchase_order_lines where order_id = p_id and not (id = any(keep));

  for l in select * from jsonb_array_elements(p_lines) loop
    if nullif(l->>'id', '') is null then
      insert into purchase_order_lines (order_id, item_id, quantity, unit, unit_price)
      values (p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), coalesce(nullif(l->>'unit_price', '')::numeric, 0));
    else
      select pl.*, i.sku, i.name_ar into old from purchase_order_lines pl join items i on i.id = pl.item_id
       where pl.id = (l->>'id')::bigint and pl.order_id = p_id;
      if not found then raise exception 'PO line not found'; end if;
      new_item := (l->>'item_id')::bigint; new_qty := (l->>'quantity')::numeric; back := 0;
      if old.received_qty > 0 and (new_item <> old.item_id or new_qty < old.received_qty) then
        if not fix then
          if new_item <> old.item_id then raise exception 'LINE_RECEIVED'; end if;
          raise exception 'QTY_BELOW_RECEIVED';
        end if;
        if new_qty is null or new_qty <= 0 then raise exception 'Quantity must be positive'; end if;
        select coalesce(sum(quantity), 0) into ret from purchase_return_lines where po_line_id = old.id;
        if new_item <> old.item_id then
          if ret > 0 then raise exception 'LINE_HAS_RETURN'; end if;
          back := least(old.received_qty, new_qty);   -- يُعاد استلامها على الصنف الصحيح
          perform _po_unreceive(old.id, old.received_qty);
          log_ := log_ || format('تغيير صنف البند من %s — %s إلى %s', old.sku, old.name_ar,
                                 (select sku || ' — ' || name_ar from items where id = new_item));
        else
          if new_qty < ret then raise exception 'MV_BELOW_RETURNED'; end if;
          perform _po_unreceive(old.id, old.received_qty - new_qty);
        end if;
        if new_qty <> old.quantity then
          log_ := log_ || format('كمية البند %s: من %s إلى %s', (select sku from items where id = new_item), trim_scale(old.quantity), trim_scale(new_qty));
        end if;
      end if;
      update purchase_order_lines set item_id = new_item, quantity = new_qty,
        unit = nullif(l->>'unit', ''), unit_price = coalesce(nullif(l->>'unit_price', '')::numeric, 0),
        received_qty = case when back > 0 then back else received_qty end
       where id = old.id;
      if back > 0 and not po.direct_unit then
        insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, ref_line_id, note)
        values ('receipt', new_item, po.warehouse_id, back, coalesce(nullif(l->>'unit_price', '')::numeric, 0), 'po', p_id, old.id, po.number);
      end if;
      -- keep the received stock valued at the corrected price
      if back = 0 and old.received_qty > 0 and coalesce(nullif(l->>'unit_price', '')::numeric, 0) <> old.unit_price then
        update stock_movements set unit_cost = coalesce(nullif(l->>'unit_price', '')::numeric, 0)
         where ref_type = 'po' and ref_id = p_id and item_id = old.item_id and movement_type = 'receipt';
      end if;
    end if;
  end loop;

  -- receiving status follows the corrected quantities
  if po.status in ('sent', 'approved', 'partially_received', 'received') then
    select coalesce(sum(received_qty), 0), coalesce(sum(quantity), 0) into recv, tot from purchase_order_lines where order_id = p_id;
    new_status := case when recv = 0 then (case when po.status in ('partially_received', 'received') then 'sent' else po.status end)
                       when recv >= tot then 'received' else 'partially_received' end;
    if new_status <> po.status then update purchase_orders set status = new_status where id = p_id; end if;
  end if;

  if cardinality(log_) > 0 and po.request_id is not null then
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    select r.id, 'admin_edit', r.status, r.status, left(po.number || ': ' || array_to_string(log_, '، '), 2000)
      from purchase_requests r where r.id = po.request_id;
  end if;
end $$;
revoke execute on function public.admin_update_po(bigint, jsonb, jsonb) from anon, public;
grant execute on function public.admin_update_po(bigint, jsonb, jsonb) to authenticated;
