-- =====================================================================
--  الوحدة تُعرَّف برقمها + دورها
--  نفس رقم الوحدة مسموح في أدوار مختلفة (مثلاً مكتب 10 في السرداب ومكتب 10 في الدور الأول)
-- =====================================================================
alter table public.building_units drop constraint if exists building_units_building_id_unit_no_key;
create unique index if not exists building_units_no_floor_uniq
  on public.building_units (building_id, unit_no, coalesce(floor, ''));
