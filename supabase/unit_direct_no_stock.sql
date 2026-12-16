-- =====================================================================
--  طلب الشراء للوحدة لا يُخزَّن ولا يؤثر على المخازن
--  الوحدات ليس لها مخازن؛ المخزن للقسيمة فقط. استلام أمر شراء الوحدة
--  (direct_unit) يُحدّث الكمية المستلمة وحالة أمر الشراء فقط، بدون أي
--  حركة مخزن، وكذلك المرتجع منه.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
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

  -- طلب الوحدة لا يُخزَّن ولا يؤثر على المخزن: يُسجَّل الاستلام في أمر الشراء فقط
  if not po.direct_unit then
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
    values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));
  end if;

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

create or replace function public.create_purchase_return(p_order bigint, p_date date, p_notes text, p_lines jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare po record; l record; x jsonb; r_id bigint; r_no text; done numeric; qty numeric; n int := 0;
begin
  if not (has_perm('po') or has_perm('receive')) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_order for update;
  if not found then raise exception 'PO not found'; end if;

  insert into purchase_returns (order_id, supplier_id, warehouse_id, invoice_no, return_date, notes)
  values (po.id, po.supplier_id, po.warehouse_id, po.invoice_no, coalesce(p_date, current_date), nullif(trim(p_notes), ''))
  returning id, number into r_id, r_no;

  for x in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    qty := nullif(x->>'qty', '')::numeric;
    if qty is null or qty <= 0 then continue; end if;
    select * into l from purchase_order_lines where id = (x->>'line_id')::bigint and order_id = po.id for update;
    if not found then raise exception 'PO line not found'; end if;
    select coalesce(sum(quantity), 0) into done from purchase_return_lines where po_line_id = l.id;
    if qty > l.received_qty - done then raise exception 'OVER_RETURN'; end if;

    insert into purchase_return_lines (return_id, po_line_id, item_id, quantity, unit_price, unit)
    values (r_id, l.id, l.item_id, qty, l.unit_price, l.unit);
    if not po.direct_unit then  -- مرتجع طلب الوحدة لا يمس المخزن
      insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
      values ('return_out', l.item_id, po.warehouse_id, -qty, l.unit_price, 'po_return', po.id,
              r_no || ' · ' || po.number || coalesce(' · ' || po.invoice_no, ''));
    end if;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'NO_LINES'; end if;
  return r_id;
end $$;
revoke execute on function public.create_purchase_return(bigint, date, text, jsonb) from anon, public;
grant execute on function public.create_purchase_return(bigint, date, text, jsonb) to authenticated;
