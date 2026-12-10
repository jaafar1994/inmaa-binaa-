-- =====================================================================
--  تعديل / حذف طلبات وأوامر الشراء بعد اكتمالها — مدير النظام فقط
-- =====================================================================

-- PR: edit header + replace lines (status is kept)
create or replace function public.admin_update_pr(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;
  if jsonb_array_length(coalesce(p_lines, '[]')) = 0 then raise exception 'NEED_LINES'; end if;

  update purchase_requests set
    warehouse_id = (p_head->>'warehouse_id')::bigint,
    unit_id      = nullif(p_head->>'unit_id', '')::bigint,
    supplier_id  = nullif(p_head->>'supplier_id', '')::bigint,
    needed_by    = nullif(p_head->>'needed_by', '')::date,
    notes        = nullif(trim(p_head->>'notes'), '')
  where id = p_id;

  delete from purchase_request_lines where request_id = p_id;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price)
  select p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), nullif(l->>'unit_price', '')::numeric
    from jsonb_array_elements(p_lines) l;

  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'admin_edit', pr.status, pr.status, nullif(trim(p_head->>'comment'), ''));
end $$;

-- PR: delete (only when it has no purchase order)
create or replace function public.admin_delete_pr(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if exists (select 1 from purchase_orders where request_id = p_id) then raise exception 'PR_HAS_PO'; end if;
  delete from purchase_requests where id = p_id;
end $$;

-- PO: edit header + lines. Received quantities and stock are protected.
create or replace function public.admin_update_po(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare po record; l jsonb; old record; recv numeric; tot numeric; new_status po_status; keep bigint[] := '{}';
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
  if exists (select 1 from purchase_order_lines where order_id = p_id and received_qty > 0 and not (id = any(keep))) then
    raise exception 'LINE_RECEIVED';
  end if;
  delete from purchase_order_lines where order_id = p_id and not (id = any(keep));

  for l in select * from jsonb_array_elements(p_lines) loop
    if nullif(l->>'id', '') is null then
      insert into purchase_order_lines (order_id, item_id, quantity, unit, unit_price)
      values (p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), coalesce(nullif(l->>'unit_price', '')::numeric, 0));
    else
      select * into old from purchase_order_lines where id = (l->>'id')::bigint and order_id = p_id;
      if not found then raise exception 'PO line not found'; end if;
      if old.received_qty > 0 and (l->>'item_id')::bigint <> old.item_id then raise exception 'LINE_RECEIVED'; end if;
      if (l->>'quantity')::numeric < old.received_qty then raise exception 'QTY_BELOW_RECEIVED'; end if;
      update purchase_order_lines set item_id = (l->>'item_id')::bigint, quantity = (l->>'quantity')::numeric,
        unit = nullif(l->>'unit', ''), unit_price = coalesce(nullif(l->>'unit_price', '')::numeric, 0)
       where id = old.id;
      -- keep the received stock valued at the corrected price
      if old.received_qty > 0 and coalesce(nullif(l->>'unit_price', '')::numeric, 0) <> old.unit_price then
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
end $$;

-- PO: delete. Received stock is taken back out of the warehouse; the request goes back to final approval.
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  for r in select item_id, sum(received_qty) q, max(unit_price) c from purchase_order_lines
            where order_id = p_id and received_qty > 0 group by item_id loop
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
    values ('adjustment', r.item_id, po.warehouse_id, -r.q, r.c, 'po_delete', p_id, 'حذف أمر الشراء ' || po.number);
  end loop;

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'gm_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'gm_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;

revoke execute on function public.admin_update_pr(bigint, jsonb, jsonb) from anon, public;
revoke execute on function public.admin_delete_pr(bigint) from anon, public;
revoke execute on function public.admin_update_po(bigint, jsonb, jsonb) from anon, public;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_update_pr(bigint, jsonb, jsonb) to authenticated;
grant execute on function public.admin_delete_pr(bigint) to authenticated;
grant execute on function public.admin_update_po(bigint, jsonb, jsonb) to authenticated;
grant execute on function public.admin_delete_po(bigint) to authenticated;
