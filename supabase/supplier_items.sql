-- =====================================================================
--  أصناف كل مورد — تُملأ تلقائياً من أوامر الشراء ويمكن تعديلها يدوياً
-- =====================================================================
create table if not exists public.supplier_items (
  id           bigint generated always as identity primary key,
  supplier_id  bigint not null references public.suppliers(id) on delete cascade,
  item_id      bigint not null references public.items(id) on delete cascade,
  last_price   numeric(14,3),
  last_date    date,
  created_at   timestamptz not null default now(),
  unique (supplier_id, item_id)
);
create index if not exists supplier_items_supplier_idx on public.supplier_items(supplier_id);

alter table public.supplier_items enable row level security;
drop policy if exists "si_read" on public.supplier_items;
create policy "si_read" on public.supplier_items for select to authenticated using (public.my_role() is not null);
drop policy if exists "si_write" on public.supplier_items;
create policy "si_write" on public.supplier_items for all to authenticated
  using (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price'))
  with check (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price'));
revoke all on public.supplier_items from anon, public;
grant select, insert, update, delete on public.supplier_items to authenticated;

-- every purchase order line links its item to the order's supplier (with the latest price)
create or replace function public.po_line_supplier_item()
returns trigger language plpgsql security definer set search_path = public as $$
declare po record;
begin
  select supplier_id, order_date, status into po from purchase_orders where id = new.order_id;
  if po.supplier_id is null or po.status = 'cancelled' then return new; end if;
  insert into supplier_items (supplier_id, item_id, last_price, last_date)
  values (po.supplier_id, new.item_id, nullif(new.unit_price, 0), po.order_date)
  on conflict (supplier_id, item_id) do update
    set last_price = coalesce(excluded.last_price, supplier_items.last_price),
        last_date  = greatest(coalesce(supplier_items.last_date, excluded.last_date), excluded.last_date);
  return new;
end $$;
drop trigger if exists trg_po_line_supplier_item on public.purchase_order_lines;
create trigger trg_po_line_supplier_item after insert or update of item_id, unit_price on public.purchase_order_lines
  for each row execute function public.po_line_supplier_item();
revoke execute on function public.po_line_supplier_item() from anon, public, authenticated;

-- fill from past orders
insert into public.supplier_items (supplier_id, item_id, last_price, last_date)
select distinct on (o.supplier_id, l.item_id) o.supplier_id, l.item_id, nullif(l.unit_price, 0), o.order_date
  from public.purchase_order_lines l join public.purchase_orders o on o.id = l.order_id
 where o.supplier_id is not null and o.status <> 'cancelled'
 order by o.supplier_id, l.item_id, o.order_date desc, l.id desc
on conflict (supplier_id, item_id) do nothing;
