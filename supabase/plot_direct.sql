-- =====================================================================
--  طلب الشراء على القسيمة لا يُخزَّن إلا إذا اختار مدير المشتريات "مخزن القسيمة"
--    القسيمة بدون وحدة  : الطلب للقسيمة نفسها، بدون تخزين
--    القسيمة مع وحدة    : الطلب للوحدة، بدون تخزين
--    مخزن القسيمة       : يُخزَّن عند الاستلام (يختاره مدير المشتريات عند التسعير)
--  العمود direct_unit يعني: "بدون تخزين" (للقسيمة نفسها أو لوحدة).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.direct_unit_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare is_site boolean;
begin
  if tg_op = 'INSERT' then
    if tg_table_name = 'purchase_orders' then
      if new.request_id is not null then
        select coalesce(new.unit_id, r.unit_id), r.direct_unit into new.unit_id, new.direct_unit
          from purchase_requests r where r.id = new.request_id;
      else
        select kind = 'site' into is_site from warehouses where id = new.warehouse_id;
        if is_site then new.direct_unit := true; end if;
      end if;
    else
      select kind = 'site' into is_site from warehouses where id = new.warehouse_id;
      if is_site then new.direct_unit := true; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.direct_unit_check() from anon, public, authenticated;
