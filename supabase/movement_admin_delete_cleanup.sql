-- =====================================================================
--  حذف حركة المخزن (المدير): يحذف معها سطر الرصيد الذي أنشأته
--  إذا أصبح رصيده صفراً ولم تبقَ عليه أي حركة أخرى.
--  ويُنظّف أسطر الرصيد الصفرية التي بقيت من حذف سابق ولا حركات عليها.
-- =====================================================================
create or replace function public.admin_delete_movement(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m record; r record; keys jsonb := '[]'::jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into m from stock_movements where id = p_id for update;
  if not found then raise exception 'MV_NOT_FOUND'; end if;
  if m.ref_type = 'po_return' then raise exception 'MV_LINKED_RETURN'; end if;

  for r in select * from stock_movements
            where id = p_id or (m.ref_type = 'transfer' and ref_type = 'transfer' and ref_id = m.ref_id and m.ref_id is not null)
            order by quantity asc
            for update loop
    perform _mv_shift_stock(r.item_id, r.warehouse_id, -r.quantity);
    if r.ref_type = 'po' and r.ref_id is not null then perform _mv_po_received(r.ref_id, r.item_id, -r.quantity); end if;
    delete from stock_movements where id = r.id;
    keys := keys || jsonb_build_array(jsonb_build_array(r.item_id, r.warehouse_id));
  end loop;

  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements x where x.item_id = s.item_id and x.warehouse_id = s.warehouse_id);
end $$;
revoke execute on function public.admin_delete_movement(bigint) from anon, public;
grant execute on function public.admin_delete_movement(bigint) to authenticated;

-- أسطر رصيد صفرية بلا أي حركة (بقايا حذف سابق)
delete from public.stock s
 where s.quantity = 0
   and not exists (select 1 from public.stock_movements x where x.item_id = s.item_id and x.warehouse_id = s.warehouse_id);
