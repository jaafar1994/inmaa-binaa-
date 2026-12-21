-- =====================================================================
--  رمز الصنف التلقائي: أول رقم فارغ في التسلسل
--  عند إضافة صنف بدون رمز يُعطى أول رقم غير مستخدم (مثلاً رقم صنف محذوف)،
--  وإن لم يوجد فراغ يُعطى الرقم التالي بعد آخر رقم. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.quick_add_item(p_name text, p_unit text, p_sku text default null)
returns public.items language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_sku  text := nullif(trim(coalesce(p_sku, '')), '');
  v_dup  public.items;
  v_row  public.items;
begin
  if not public.has_perm('items') then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'ITEM_NAME_REQUIRED'; end if;
  -- one at a time, so two users can't add the same name/code together
  lock table public.items in share row exclusive mode;
  select * into v_dup from public.items where public.item_norm_name(name_ar) = public.item_norm_name(v_name) limit 1;
  if found then raise exception 'DUP_ITEM_NAME:%', v_dup.sku; end if;
  if v_sku is null then
    select min(n)::text into v_sku
      from generate_series(1::bigint, (select coalesce(max(case when sku ~ '^\d{1,15}$' then sku::bigint end), 0) + 1 from public.items)) n
      where not exists (select 1 from public.items where sku ~ '^\d{1,15}$' and sku::bigint = n);
  elsif exists (select 1 from public.items where lower(sku) = lower(v_sku)) then
    raise exception 'DUP_ITEM_SKU';
  end if;
  insert into public.items (sku, name_ar, unit)
    values (v_sku, v_name, coalesce(nullif(trim(p_unit), ''), 'حبة'))
    returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.quick_add_item(text, text, text) from anon, public;
grant execute on function public.quick_add_item(text, text, text) to authenticated;
