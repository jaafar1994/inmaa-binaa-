-- =====================================================================
--  وحدات القسيمة (شقق / أدوار / محلات ...) — building units
-- =====================================================================
create table if not exists public.building_units (
  id           bigint generated always as identity primary key,
  building_id  bigint not null references public.buildings(id) on delete cascade,
  unit_no      text not null,                         -- رقم الوحدة
  unit_type    text not null default 'apartment',     -- نوع الوحدة
  floor        text,                                  -- الدور
  notes        text,
  created_at   timestamptz not null default now()
);
create index if not exists building_units_building_idx on public.building_units(building_id);
-- رقم الوحدة + الدور (نفس الرقم مسموح في أدوار مختلفة)
create unique index if not exists building_units_no_floor_uniq
  on public.building_units (building_id, unit_no, coalesce(floor, ''));

alter table public.building_units enable row level security;
drop policy if exists "bu_read" on public.building_units;
create policy "bu_read" on public.building_units for select to authenticated using (public.my_role() is not null);
drop policy if exists "bu_insert" on public.building_units;
create policy "bu_insert" on public.building_units for insert to authenticated
  with check (public.has_role(array['admin','storekeeper','purchasing']::text[]));
drop policy if exists "bu_update" on public.building_units;
create policy "bu_update" on public.building_units for update to authenticated
  using (public.has_role(array['admin','storekeeper','purchasing']::text[]))
  with check (public.has_role(array['admin','storekeeper','purchasing']::text[]));
drop policy if exists "bu_delete" on public.building_units;
create policy "bu_delete" on public.building_units for delete to authenticated
  using (public.has_role(array['admin','storekeeper','purchasing']::text[]));

revoke all on public.building_units from anon, public;
grant select, insert, update, delete on public.building_units to authenticated;
