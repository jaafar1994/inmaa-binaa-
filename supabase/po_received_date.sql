-- =====================================================================
--  أمر الشراء: تاريخ الاستلام بدل تاريخ التوريد المتوقع
--  العمود received_date يُعبّأ تلقائياً عند اكتمال استلام الأمر (الحالة: مستلم بالكامل)
--  بتوقيت الكويت، ويُفرَّغ إذا رجع الأمر لحالة غير مستلم بالكامل (مثلاً بعد تعديل الكميات).
--  الأوامر المستلمة سابقاً: يُؤخذ تاريخ آخر حركة استلام لها، أو من سجل النشاط، أو تاريخ إنشائها.
--  لا يحذف أي بيانات (عمود تاريخ التوريد المتوقع يبقى كما هو)، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists received_date date;

create or replace function public.po_set_received_date()
returns trigger language plpgsql as $$
begin
  if new.status = 'received' then
    if old.status is distinct from 'received' or new.received_date is null then
      new.received_date := (now() at time zone 'Asia/Kuwait')::date;
    end if;
  else
    new.received_date := null;
  end if;
  return new;
end $$;
revoke execute on function public.po_set_received_date() from anon, public, authenticated;

drop trigger if exists trg_po_received_date on public.purchase_orders;
create trigger trg_po_received_date before update of status on public.purchase_orders
  for each row execute function public.po_set_received_date();

-- تعبئة الأوامر المستلمة سابقاً
update public.purchase_orders o set received_date = coalesce(
  (select max((m.created_at at time zone 'Asia/Kuwait')::date) from public.stock_movements m
    where m.ref_type = 'po' and m.ref_id = o.id and m.movement_type = 'receipt'),
  (select max((a.created_at at time zone 'Asia/Kuwait')::date) from public.audit_log a
    where a.table_name = 'purchase_orders' and a.record_id = o.id::text and a.new_data->>'status' = 'received'),
  (o.created_at at time zone 'Asia/Kuwait')::date)
 where o.status = 'received' and o.received_date is null;
