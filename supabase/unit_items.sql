-- =====================================================================
--  الأصناف الأساسية للوحدة — basic items installed in each unit
--  (e.g. water heater / سخان, A/C compressor / كمبرسر) with quantity & notes.
--  Safe to run more than once; deletes no data.
-- =====================================================================
create table if not exists public.unit_items (
  id          bigint generated always as identity primary key,
  unit_id     bigint not null references public.building_units(id) on delete cascade,
  item_id     bigint not null references public.items(id),
  quantity    numeric(14,3) not null default 1 check (quantity > 0),
  notes       text,
  created_at  timestamptz not null default now(),
  unique (unit_id, item_id)
);
create index if not exists unit_items_unit_idx on public.unit_items(unit_id);
create index if not exists unit_items_item_idx on public.unit_items(item_id);

alter table public.unit_items enable row level security;
drop policy if exists "ui_read" on public.unit_items;
create policy "ui_read" on public.unit_items for select to authenticated using (public.my_role() is not null);
drop policy if exists "ui_insert" on public.unit_items;
create policy "ui_insert" on public.unit_items for insert to authenticated
  with check (public.has_perm('buildings'));
drop policy if exists "ui_update" on public.unit_items;
create policy "ui_update" on public.unit_items for update to authenticated
  using (public.has_perm('buildings'))
  with check (public.has_perm('buildings'));
drop policy if exists "ui_delete" on public.unit_items;
create policy "ui_delete" on public.unit_items for delete to authenticated
  using (public.has_perm('buildings'));
revoke all on public.unit_items from anon, public;
grant select, insert, update, delete on public.unit_items to authenticated;

-- سجل النشاط (audit log) — only if the audit function exists
do $$
begin
  if to_regprocedure('public.audit_row()') is not null then
    drop trigger if exists trg_audit on public.unit_items;
    create trigger trg_audit after insert or update or delete on public.unit_items
      for each row execute function public.audit_row();
  end if;
end $$;
