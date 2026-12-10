-- =====================================================================
--  حذف أمر الشراء يحذف أيضاً أسطر المخزون الصفرية التي لم تعد لها حركات
-- =====================================================================
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  create temp table if not exists _po_del_keys (item_id bigint, warehouse_id bigint) on commit drop;
  delete from _po_del_keys;
  insert into _po_del_keys select distinct item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id;
  insert into _po_del_keys select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type = 'po' and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id;

  -- stock lines left at zero with no other movements disappear from the stock page
  delete from stock s using _po_del_keys k
   where s.item_id = k.item_id and s.warehouse_id = k.warehouse_id and s.quantity = 0
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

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
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;
