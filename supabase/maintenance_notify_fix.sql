-- =====================================================================
--  تصحيح إشعارات الصيانة (بعد فصلها عن المقاولات)
--  1) حساب مربوط بقسائم محددة لا تصله إشعارات طلبات صيانة قسائم أخرى (كان المنع لطلبات المقاولات فقط)
--  2) إشعار «تم استلام أمر الشراء بالكامل» لأمر الصيانة يذهب لمسؤول مشتريات الصيانة بدل مدير المشتريات
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد maintenance_rfq.sql
-- =====================================================================
create or replace function public.notification_scope()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare doc_id bigint; wh bigint; found_doc boolean := true;
begin
  if public.user_buildings(new.user_id) is null or new.link is null then return new; end if;
  if new.link like '#/reports/low%' then return null; end if;  -- حد الطلب يخص المخزون كله
  doc_id := nullif(substring(new.link from '^#/(?:m?requests|orders|rfq)/(\d+)'), '')::bigint;
  if doc_id is null then return new; end if;
  if new.link ~ '^#/m?requests/' then
    select warehouse_id into wh from purchase_requests where id = doc_id and requested_by is distinct from new.user_id;
    found_doc := found;
  elsif new.link like '#/orders/%' then
    select warehouse_id into wh from purchase_orders where id = doc_id;
    found_doc := found;
  else
    select warehouse_id into wh from rfqs where id = doc_id and created_by is distinct from new.user_id;
    found_doc := found;
  end if;
  if found_doc and not public.user_wh_ok(new.user_id, wh) then return null; end if;
  return new;
end $function$;

create or replace function public.po_received_notify()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare req uuid; sup text; buyer text := case when new.request_type is not distinct from 'maintenance' then 'maint_purchasing' else 'purchasing' end;
begin
  if new.status = 'received' and old.status is distinct from 'received' then
    select coalesce(name, '') into sup from suppliers where id = new.supplier_id;
    perform notify_roles(array[buyer], auth.uid(), 'po_received',
      'تم استلام أمر الشراء بالكامل', 'Purchase order fully received',
      new.number || ' — ' || sup, '#/orders/' || new.id);
    select requested_by into req from purchase_requests where id = new.request_id;
    if req is not null and req is distinct from auth.uid()
       and not exists (select 1 from profiles where id = req and role::text = buyer) then
      perform notify_users(array[req], 'po_received',
        'وصلت المواد المطلوبة', 'Your requested materials were received',
        new.number || ' — ' || sup, '#/orders/' || new.id);
    end if;
  end if;
  return new;
end $function$;
