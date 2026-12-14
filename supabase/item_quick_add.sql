-- =====================================================================
--  إضافة صنف جديد من داخل البنود (طلب الشراء / أمر الشراء / عرض السعر)
--  تمنع تكرار الرمز وتكرار اسم الصنف، والرمز التالي يُعطى تلقائياً إذا تُرك فارغاً
-- =====================================================================
create or replace function public.item_norm_name(p text)
returns text language sql immutable set search_path = public as $$
  select trim(regexp_replace(regexp_replace(regexp_replace(
    translate(regexp_replace(lower(coalesce(p, '')), '[ً-ْـ]', '', 'g'),
              'أإآٱةى٠١٢٣٤٥٦٧٨٩×', 'ااااهي0123456789*'),
    '(\d)\s*[xX]\s*(\d)', '\1*\2', 'g'), '\s*\*\s*', '*', 'g'), '\s+', ' ', 'g'))
$$;

create or replace function public.quick_add_item(p_name text, p_unit text, p_sku text default null)
returns public.items language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_sku  text := nullif(trim(coalesce(p_sku, '')), '');
  v_dup  public.items;
  v_row  public.items;
begin
  if not (public.has_perm('pr') or public.has_perm('items') or public.has_perm('rfq')
          or public.has_perm('price') or public.has_perm('po')) then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'ITEM_NAME_REQUIRED'; end if;
  -- one at a time, so two users can't add the same name/code together
  lock table public.items in share row exclusive mode;
  select * into v_dup from public.items where public.item_norm_name(name_ar) = public.item_norm_name(v_name) limit 1;
  if found then raise exception 'DUP_ITEM_NAME:%', v_dup.sku; end if;
  if v_sku is null then
    select (coalesce(max(case when sku ~ '^\d+$' then sku::bigint end), 0) + 1)::text into v_sku from public.items;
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
