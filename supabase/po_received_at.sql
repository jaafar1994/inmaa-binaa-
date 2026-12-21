-- =====================================================================
--  أمر الشراء: وقت الاستلام مع تاريخه
--  العمود received_at (تاريخ ووقت) يُعبّأ تلقائياً مع received_date عند اكتمال استلام الأمر،
--  ويُفرَّغ معه إذا رجع الأمر لحالة غير مستلم بالكامل.
--  الأوامر المستلمة سابقاً: يُؤخذ وقت آخر حركة استلام لها، أو من سجل النشاط؛ وإن لم يوجد يبقى فارغاً
--  (فيظهر التاريخ وحده). لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists received_at timestamptz;

create or replace function public.po_set_received_date()
returns trigger language plpgsql as $$
begin
  if new.status = 'received' then
    if old.status is distinct from 'received' or new.received_date is null then
      new.received_date := (now() at time zone 'Asia/Kuwait')::date;
      new.received_at := now();
    end if;
  else
    new.received_date := null;
    new.received_at := null;
  end if;
  return new;
end $$;
revoke execute on function public.po_set_received_date() from anon, public, authenticated;

-- تعبئة وقت الاستلام للأوامر المستلمة سابقاً (فقط إذا كان يطابق تاريخ الاستلام المسجّل)
update public.purchase_orders o set received_at = x.at
  from (
    select o2.id, coalesce(
      (select max(m.created_at) from public.stock_movements m
        where m.ref_type = 'po' and m.ref_id = o2.id and m.movement_type = 'receipt'),
      (select max(a.created_at) from public.audit_log a
        where a.table_name = 'purchase_orders' and a.record_id = o2.id::text and a.new_data->>'status' = 'received'
          and (a.old_data->>'status') is distinct from 'received')) as at
    from public.purchase_orders o2 where o2.status = 'received' and o2.received_at is null
  ) x
 where o.id = x.id and x.at is not null
   and (x.at at time zone 'Asia/Kuwait')::date = o.received_date;
