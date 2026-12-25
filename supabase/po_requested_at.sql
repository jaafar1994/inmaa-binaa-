-- =====================================================================
--  وقت تقديم الطلب على أمر الشراء (requested_at): منه يبدأ مؤقت السرعة في تقرير «أداء المشتريات»
--  • يُنسخ من طلب الشراء عند إصدار الأمر، وتُعبّأ الأوامر السابقة مرة واحدة.
--  • محفوظ على الأمر لأن بعض من يرى أوامر الشراء لا يرى طلبات الشراء.
--  لا يغيّر أي بيانات موجودة، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists requested_at timestamptz;

create or replace function public.po_requested_at()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.requested_at := (select created_at from purchase_requests where id = new.request_id);
  return new;
end $$;
revoke execute on function public.po_requested_at() from public, anon, authenticated;
drop trigger if exists trg_po_requested_at on public.purchase_orders;
create trigger trg_po_requested_at before insert on public.purchase_orders
  for each row execute function public.po_requested_at();

-- الأوامر السابقة (بدون تشغيل التنبيهات والفحوصات، لأن العمود الجديد وحده يتغيّر)
do $$ begin
  alter table public.purchase_orders disable trigger user;
  update public.purchase_orders o set requested_at = r.created_at
    from public.purchase_requests r where r.id = o.request_id and o.requested_at is null;
  alter table public.purchase_orders enable trigger user;
end $$;

notify pgrst, 'reload schema';
