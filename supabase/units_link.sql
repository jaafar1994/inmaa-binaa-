-- =====================================================================
--  ربط الوحدات بالصرف وطلبات الشراء وأوامر الشراء (تقرير الوحدة)
-- =====================================================================
alter table public.stock_movements   add column if not exists unit_id bigint references public.building_units(id) on delete set null;
alter table public.purchase_requests add column if not exists unit_id bigint references public.building_units(id) on delete set null;
alter table public.purchase_orders   add column if not exists unit_id bigint references public.building_units(id) on delete set null;
create index if not exists stock_movements_unit_idx   on public.stock_movements(unit_id)   where unit_id is not null;
create index if not exists purchase_requests_unit_idx on public.purchase_requests(unit_id) where unit_id is not null;
create index if not exists purchase_orders_unit_idx   on public.purchase_orders(unit_id)   where unit_id is not null;

-- The unit must belong to the plot whose warehouse is used
create or replace function public.check_unit_warehouse()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_id is not null and not exists (
       select 1 from building_units u join buildings b on b.id = u.building_id
        where u.id = new.unit_id and b.warehouse_id = new.warehouse_id) then
    raise exception 'UNIT_MISMATCH';
  end if;
  return new;
end $$;

-- Purchase orders created from a request inherit its unit
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_id is null and new.request_id is not null then
    select unit_id into new.unit_id from purchase_requests where id = new.request_id;
  end if;
  return new;
end $$;

drop trigger if exists trg_po_inherit_unit on public.purchase_orders;
create trigger trg_po_inherit_unit before insert on public.purchase_orders
  for each row execute function public.po_inherit_unit();
drop trigger if exists trg_unit_wh_po on public.purchase_orders;
create trigger trg_unit_wh_po before insert or update of unit_id, warehouse_id on public.purchase_orders
  for each row execute function public.check_unit_warehouse();
drop trigger if exists trg_unit_wh_pr on public.purchase_requests;
create trigger trg_unit_wh_pr before insert or update of unit_id, warehouse_id on public.purchase_requests
  for each row execute function public.check_unit_warehouse();
drop trigger if exists trg_unit_wh_sm on public.stock_movements;
create trigger trg_unit_wh_sm before insert on public.stock_movements
  for each row execute function public.check_unit_warehouse();

revoke execute on function public.check_unit_warehouse() from anon, public;
revoke execute on function public.po_inherit_unit() from anon, public;
