-- =====================================================================
--  المبلغ المسحوب من رصيد المورد يتبع أمر الشراء
--  1) إلغاء أمر مدفوع من الرصيد: يعود المبلغ إلى الرصيد، ويرجع الأمر وطلبه "لم يتم الدفع".
--  2) تعديل أمر مدفوع من الرصيد (الكميات أو الأسعار أو الخصم أو المورد): يتعدّل المبلغ المسحوب معه.
--     إذا كان الرصيد لا يكفي يُرفض التعديل كله ولا يصبح الرصيد سالباً.
--  الأوامر المدفوعة بطرق أخرى لا تتأثر. لا يغيّر أي حركة سابقة، ويمكن تشغيله أكثر من مرة.
--  يُشغَّل بعد balance_pay_returns.sql
-- =====================================================================
create or replace function public.po_balance_sync()
returns trigger language plpgsql security definer set search_path = public as $$
declare po record; led record; net numeric; oid_ bigint;
begin
  if tg_table_name = 'purchase_order_lines' then
    oid_ := case when tg_op = 'DELETE' then old.order_id else new.order_id end;
  else
    oid_ := new.id;
  end if;
  select * into po from purchase_orders where id = oid_;
  if not found or not po.paid or po.payment_method is distinct from 'balance' or po.status = 'cancelled' then return null; end if;
  -- تعديل المسودة يحذف البنود ثم يضيفها: لا حساب قبل عودة البنود
  if not exists (select 1 from purchase_order_lines where order_id = oid_) then return null; end if;

  select * into led from supplier_ledger where order_id = oid_;
  perform 1 from suppliers where id in (po.supplier_id, led.supplier_id) order by id for update;
  select round(coalesce(sum(quantity * coalesce(unit_price, 0)), 0) - coalesce(po.discount, 0) - po_returns_value(oid_), 3)
    into net from purchase_order_lines where order_id = oid_;
  if net is not distinct from led.amount and po.supplier_id is not distinct from led.supplier_id then return null; end if;

  if net <= 0 then
    delete from supplier_ledger where order_id = oid_;
    return null;
  end if;
  if (supplier_balance_of(po.supplier_id) + (case when led.supplier_id = po.supplier_id then led.amount else 0 end)) < net then
    raise exception 'INSUFFICIENT_BALANCE';
  end if;
  if led.id is null then
    insert into supplier_ledger (supplier_id, kind, amount, entry_date, order_id, notes)
    values (po.supplier_id, 'withdraw', net, current_date, oid_, po.number);
  else
    update supplier_ledger set supplier_id = po.supplier_id, amount = net where id = led.id;
  end if;
  return null;
end $$;
revoke execute on function public.po_balance_sync() from public, anon, authenticated;

-- مؤجّلة لنهاية العملية حتى تكتمل كل البنود
drop trigger if exists trg_balance_pol on public.purchase_order_lines;
create constraint trigger trg_balance_pol after insert or delete or update of quantity, unit_price on public.purchase_order_lines
  deferrable initially deferred for each row execute function public.po_balance_sync();
drop trigger if exists trg_balance_po on public.purchase_orders;
create constraint trigger trg_balance_po after update of supplier_id, discount on public.purchase_orders
  deferrable initially deferred for each row execute function public.po_balance_sync();

create or replace function public.set_po_status(p_id bigint, p_status po_status)
returns void language plpgsql security definer set search_path = public as $$
declare cur po_status; po record;
begin
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;
  cur := po.status;

  if p_status = 'approved' then
    if not has_perm('approve') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'draft' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'approved', approved_by = auth.uid() where id = p_id;
  elsif p_status = 'sent' then
    if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'approved' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'sent' where id = p_id;
  elsif p_status = 'cancelled' then
    if not has_perm('po_del') then raise exception 'NOT_ALLOWED'; end if;
    if cur not in ('draft', 'approved', 'sent') then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'cancelled' where id = p_id;
    if po.paid and po.payment_method = 'balance' then  -- يعود المبلغ إلى رصيدنا لدى المورد
      perform 1 from suppliers where id = po.supplier_id for update;
      delete from supplier_ledger where order_id = p_id;
      update purchase_orders set paid = false, paid_at = null where id = p_id;
      update purchase_requests set paid = false, paid_at = null where po_id = p_id;
    end if;
  else
    raise exception 'INVALID_STATUS';
  end if;
end $$;
