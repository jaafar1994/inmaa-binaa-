-- =====================================================================
--  وحدات القياس الإضافية (غير الوحدات الثابتة في التطبيق) — تُضاف من قائمة الوحدة في البنود
--  يمنع تكرار اسم الوحدة (مع الوحدات الثابتة ومع المضافة)
-- =====================================================================
create table if not exists public.measure_units (
  id          bigint generated always as identity primary key,
  name_ar     text not null,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);
create unique index if not exists measure_units_name_uq on public.measure_units (public.item_norm_name(name_ar));

alter table public.measure_units enable row level security;
drop policy if exists "mu_read" on public.measure_units;
create policy "mu_read" on public.measure_units for select to authenticated using (public.my_role() is not null);
drop policy if exists "mu_delete" on public.measure_units;
create policy "mu_delete" on public.measure_units for delete to authenticated using (public.has_perm('delete'));
grant select, delete on public.measure_units to authenticated;

create or replace function public.add_measure_unit(p_name text)
returns public.measure_units language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_row  public.measure_units;
begin
  if not (public.has_perm('pr') or public.has_perm('items') or public.has_perm('rfq')
          or public.has_perm('price') or public.has_perm('po')) then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'UNIT_NAME_REQUIRED'; end if;
  -- the fixed units in the app (js/app.js UNITS)
  if public.item_norm_name(v_name) in (select public.item_norm_name(x) from unnest(array[
       'حبة','كيس','متر','كرتون','علبة','ربطة','لفة','برميل','درام','طبلية','درب','طن','كيلو','نساف',
       'Piece','Bag','Meter','Carton','Box','Bundle','Roll','Barrel','Drum','Pallet','Darb','Ton','Kilo','Truckload']) x)
     or exists (select 1 from public.measure_units where public.item_norm_name(name_ar) = public.item_norm_name(v_name)) then
    raise exception 'DUP_UNIT';
  end if;
  insert into public.measure_units (name_ar) values (v_name) returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.add_measure_unit(text) from anon, public;
grant execute on function public.add_measure_unit(text) to authenticated;
