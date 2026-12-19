-- =====================================================================
--  أنواع الوحدات الإضافية (غير الأنواع الثابتة في التطبيق) — تُضاف من قائمة "نوع الوحدة" في نافذة الوحدة
--  يُحفظ اسم النوع نفسه في building_units.unit_type، ويمنع تكرار الاسم (مع الأنواع الثابتة ومع المضافة)
--  لا يحذف أي بيانات
-- =====================================================================
create table if not exists public.unit_types (
  id          bigint generated always as identity primary key,
  name_ar     text not null,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);
create unique index if not exists unit_types_name_uq on public.unit_types (public.item_norm_name(name_ar));

alter table public.unit_types enable row level security;
drop policy if exists "ut_read" on public.unit_types;
create policy "ut_read" on public.unit_types for select to authenticated using (public.my_role() is not null);
drop policy if exists "ut_delete" on public.unit_types;
create policy "ut_delete" on public.unit_types for delete to authenticated using (public.has_perm('delete'));
grant select, delete on public.unit_types to authenticated;

create or replace function public.add_unit_type(p_name text)
returns public.unit_types language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_row  public.unit_types;
begin
  if not (public.has_perm('buildings') or public.has_perm('buildings_edit')) then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'UNIT_TYPE_REQUIRED'; end if;
  -- the fixed unit types in the app (js/app.js UNIT_TYPES + their labels)
  if public.item_norm_name(v_name) in (select public.item_norm_name(x) from unnest(array[
       'apartment','floor','shop','office','basement','annex','roof','other',
       'شقة','دور','محل','مكتب','سرداب','ملحق','سطح','أخرى',
       'Apartment','Full floor','Shop','Office','Basement','Annex','Roof','Other']) x)
     or exists (select 1 from public.unit_types where public.item_norm_name(name_ar) = public.item_norm_name(v_name)) then
    raise exception 'DUP_UNIT_TYPE';
  end if;
  insert into public.unit_types (name_ar) values (v_name) returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.add_unit_type(text) from anon, public;
grant execute on function public.add_unit_type(text) to authenticated;
