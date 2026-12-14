-- =====================================================================
--  فاتورة مرتجع المشتريات (Purchase return)
--  ترتبط بأمر شراء وتحمل رقم فاتورة المورد المسجّل فيه، وتخصم الكميات
--  المرتجعة من المخزون (لا يصبح الرصيد سالباً).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type public.movement_type add value if not exists 'return_out';  -- مرتجع للمورد

create table if not exists public.purchase_returns (
  id            bigint generated always as identity primary key,
  number        text unique,                       -- RET-2026-00001
  order_id      bigint not null references public.purchase_orders(id) on delete cascade,
  supplier_id   bigint not null references public.suppliers(id),
  warehouse_id  bigint not null references public.warehouses(id),
  invoice_no    text,                              -- رقم فاتورة المورد من أمر الشراء
  return_date   date not null default current_date,
  notes         text,
  created_by    uuid default auth.uid() references public.profiles(id),
  created_at    timestamptz not null default now()
);
create index if not exists purchase_returns_order_idx on public.purchase_returns(order_id);
create index if not exists purchase_returns_date_idx on public.purchase_returns(return_date);

create table if not exists public.purchase_return_lines (
  id          bigint generated always as identity primary key,
  return_id   bigint not null references public.purchase_returns(id) on delete cascade,
  po_line_id  bigint references public.purchase_order_lines(id) on delete set null,
  item_id     bigint not null references public.items(id),
  quantity    numeric(14,3) not null check (quantity > 0),
  unit_price  numeric(14,3) not null default 0,
  unit        text
);
create index if not exists purchase_return_lines_ret_idx on public.purchase_return_lines(return_id);
create index if not exists purchase_return_lines_pol_idx on public.purchase_return_lines(po_line_id);

drop trigger if exists trg_ret_number on public.purchase_returns;
create trigger trg_ret_number before insert on public.purchase_returns
  for each row execute function public.set_doc_number('RET');

-- القراءة للجميع؛ الإضافة فقط عبر الدالة create_purchase_return
alter table public.purchase_returns enable row level security;
alter table public.purchase_return_lines enable row level security;
drop policy if exists "read_all" on public.purchase_returns;
create policy "read_all" on public.purchase_returns for select to authenticated using (public.my_role() is not null);
drop policy if exists "read_all" on public.purchase_return_lines;
create policy "read_all" on public.purchase_return_lines for select to authenticated using (public.my_role() is not null);
revoke all on public.purchase_returns, public.purchase_return_lines from anon, public;
grant select on public.purchase_returns, public.purchase_return_lines to authenticated;

-- المرتجع يُخصم من الرصيد مثل الصرف
create or replace function public.apply_stock_movement()
returns trigger language plpgsql security definer set search_path = public as $$
declare new_qty numeric;
begin
  if new.movement_type in ('receipt', 'transfer_in') and new.quantity < 0 then
    raise exception 'Quantity must be positive for %', new.movement_type;
  end if;
  if new.movement_type::text in ('issue', 'transfer_out', 'return_out') and new.quantity > 0 then
    new.quantity := -new.quantity;
  end if;

  insert into public.stock (item_id, warehouse_id, quantity)
  values (new.item_id, new.warehouse_id, 0)
  on conflict (item_id, warehouse_id) do nothing;

  select quantity + new.quantity into new_qty from public.stock
   where item_id = new.item_id and warehouse_id = new.warehouse_id for update;

  if new_qty < 0 then
    raise exception 'INSUFFICIENT_STOCK';
  end if;

  update public.stock
     set quantity = new_qty, updated_at = now()
   where item_id = new.item_id and warehouse_id = new.warehouse_id;
  return new;
end $$;

-- إنشاء فاتورة مرتجع: p_lines = [{ "line_id": 1, "qty": 2 }, ...]
-- الكمية المرتجعة لا تتجاوز (المستلم − ما سبق إرجاعه) لكل بند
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
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
    values ('return_out', l.item_id, po.warehouse_id, -qty, l.unit_price, 'po_return', po.id,
            r_no || ' · ' || po.number || coalesce(' · ' || po.invoice_no, ''));
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'NO_LINES'; end if;
  return r_id;
end $$;
revoke execute on function public.create_purchase_return(bigint, date, text, jsonb) from anon, public;
grant execute on function public.create_purchase_return(bigint, date, text, jsonb) to authenticated;

-- حذف أمر الشراء (المدير): يحسب المرتجعات أيضاً عند عكس حركات الاستلام
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete', 'po_return') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type in ('po', 'po_return') and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete', 'po_return') and ref_id = p_id;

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

-- سجل النشاط يشمل المرتجعات
drop trigger if exists trg_audit on public.purchase_returns;
create trigger trg_audit after insert or update or delete on public.purchase_returns
  for each row execute function public.audit_row();
drop trigger if exists trg_audit on public.purchase_return_lines;
create trigger trg_audit after insert or update or delete on public.purchase_return_lines
  for each row execute function public.audit_row();
