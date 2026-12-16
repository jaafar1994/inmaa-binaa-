-- =====================================================================
--  طلب شراء للمخزن (من صفحة حركات المخزن): بدون موافقات.
--  ينشئه مدير المشتريات كأمر شراء ويُعتمد فوراً، ويُخزَّن عند الاستلام
--  (حتى لو كان المخزن مخزن قسيمة).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.store_po_approve(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record;
begin
  if not (has_perm('po') and has_perm('price')) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;
  if po.status <> 'draft' or po.request_id is not null then raise exception 'INVALID_STATUS'; end if;
  if not exists (select 1 from purchase_order_lines where order_id = p_id) then raise exception 'NEED_LINES'; end if;
  update purchase_orders set status = 'approved', approved_by = auth.uid(), direct_unit = false, unit_id = null
   where id = p_id;
end $$;
revoke execute on function public.store_po_approve(bigint) from anon, public;
grant execute on function public.store_po_approve(bigint) to authenticated;
