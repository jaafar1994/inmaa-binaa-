-- =====================================================================
--  إشعارات الموافقات: قيمة الطلب بعد خصم المورد (إن وُجد)
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.pr_event_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pr record; total numeric; amount text; po record; who uuid := new.user_id;
  link text := '#/requests/' || new.request_id;
  requester uuid[];
begin
  select r.*, coalesce(w.name_ar, '') as wname, coalesce(p.full_name, '') as req_name
    into pr
    from purchase_requests r
    left join warehouses w on w.id = r.warehouse_id
    left join profiles p on p.id = r.requested_by
   where r.id = new.request_id;
  if not found then return new; end if;
  requester := case when pr.requested_by is distinct from who then array[pr.requested_by] else array[]::uuid[] end;
  select sum(quantity * coalesce(unit_price, 0)) into total from purchase_request_lines where request_id = pr.id;
  -- القيمة بعد خصم المورد، مع ذكر الخصم إن وُجد
  amount := to_char(coalesce(total, 0) - coalesce(pr.discount, 0), 'FM999,999,999,990.000') || ' د.ك'
    || case when coalesce(pr.discount, 0) > 0 then ' (بعد خصم ' || to_char(pr.discount, 'FM999,999,999,990.000') || ' د.ك)' else '' end;

  if new.action = 'submit' then
    perform notify_roles(array['purchasing'], who, 'pr_submitted',
      'طلب شراء جديد بانتظار التسعير', 'New purchase request to price',
      pr.number || ' — ' || pr.req_name || case when pr.wname <> '' then ' — ' || pr.wname else '' end, link);

  elsif new.action = 'price' then
    perform notify_roles(array['general_manager'], who, 'pr_priced',
      'طلب شراء بانتظار موافقتك', 'Purchase request awaiting your approval',
      pr.number || ' — ' || amount || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_approve' then
    perform notify_roles(array['finance'], who, 'pr_approved',
      'وافق المدير العام — بانتظار موافقة المالية', 'Approved by GM — awaiting finance approval',
      pr.number || ' — ' || amount, link);

  elsif new.action = 'fin_approve' then
    perform notify_roles(array['purchasing'], who, 'pr_approved',
      'وافقت المالية — بانتظار الاعتماد النهائي', 'Approved by finance — awaiting final approval',
      pr.number || ' — ' || amount, link);
    perform notify_users(requester, 'pr_approved',
      'تمت الموافقة على طلب الشراء', 'Your purchase request was approved', pr.number, link);

  elsif new.action = 'fin_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعادت المالية الطلب للتعديل', 'Finance returned the request for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'fin_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفضت المالية طلب الشراء', 'Finance rejected the purchase request',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعاد المدير العام الطلب للتعديل', 'Request returned for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفض المدير العام طلب الشراء', 'Purchase request rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'final_approve' then
    select o.id, o.number, coalesce(s.name, '') as supplier into po
      from purchase_orders o left join suppliers s on s.id = o.supplier_id where o.id = pr.po_id;
    if found then
      perform notify_users(requester, 'po_issued',
        'صدر أمر الشراء لطلبك', 'A purchase order was issued for your request',
        pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
      perform notify_roles(array['storekeeper'], who, 'po_issued',
        'أمر شراء جديد — استعد للاستلام', 'New purchase order — prepare to receive',
        po.number || ' — ' || po.supplier || case when pr.wname <> '' then ' — ' || pr.wname else '' end, '#/orders/' || po.id);
    end if;
  end if;
  return new;
end $$;
