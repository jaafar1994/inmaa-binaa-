-- =====================================================================
--  كفالات الوحدات — warranty per unit & item (e.g. water heater)
-- =====================================================================
create table if not exists public.unit_warranties (
  id           bigint generated always as identity primary key,
  unit_id      bigint not null references public.building_units(id) on delete cascade,
  item_id      bigint not null references public.items(id),
  supplier_id  bigint references public.suppliers(id),
  start_date   date not null,
  end_date     date not null,
  notes        text,
  created_at   timestamptz not null default now(),
  check (end_date >= start_date)
);
create index if not exists unit_warranties_unit_idx on public.unit_warranties(unit_id);
create index if not exists unit_warranties_item_idx on public.unit_warranties(item_id);

alter table public.unit_warranties enable row level security;
drop policy if exists "uw_read" on public.unit_warranties;
create policy "uw_read" on public.unit_warranties for select to authenticated using (public.my_role() is not null);
drop policy if exists "uw_insert" on public.unit_warranties;
create policy "uw_insert" on public.unit_warranties for insert to authenticated
  with check (public.has_role(array['admin','storekeeper','purchasing']::text[]));
drop policy if exists "uw_update" on public.unit_warranties;
create policy "uw_update" on public.unit_warranties for update to authenticated
  using (public.has_role(array['admin','storekeeper','purchasing']::text[]))
  with check (public.has_role(array['admin','storekeeper','purchasing']::text[]));
drop policy if exists "uw_delete" on public.unit_warranties;
create policy "uw_delete" on public.unit_warranties for delete to authenticated
  using (public.has_role(array['admin','storekeeper','purchasing']::text[]));
revoke all on public.unit_warranties from anon, public;
grant select, insert, update, delete on public.unit_warranties to authenticated;
