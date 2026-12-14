-- =====================================================================
--  رصيد المورد: تعديل حركة (المبلغ، التاريخ، نوع الدفع، الملاحظات)
--  + نوع الدفع "خصم من الرصيد" يمكن اختياره في طلب الشراء قبل أمر الشراء.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.supplier_ledger_update(p_id bigint, p_amount numeric, p_date date,
  p_method text, p_cheque text, p_notes text)
returns void language plpgsql security definer set search_path = public as $$
declare e record; m text := nullif(p_method, ''); c text; bal numeric;
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
  select * into e from supplier_ledger where id = p_id;
  if not found then raise exception 'Entry not found'; end if;
  if e.order_id is not null then raise exception 'NOT_ALLOWED'; end if;  -- حركة دفع أمر شراء تُعدّل من الدفع في أمر الشراء
  perform 1 from suppliers where id = e.supplier_id for update;
  if e.kind = 'withdraw' then m := null; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  -- الرصيد بعد التعديل لا يصبح سالباً
  bal := supplier_balance_of(e.supplier_id) - (case when e.kind = 'deposit' then 1 else -1 end) * (e.amount - round(p_amount, 3));
  if bal < 0 then raise exception 'INSUFFICIENT_BALANCE'; end if;
  update supplier_ledger set amount = round(p_amount, 3), entry_date = coalesce(p_date, entry_date),
         payment_method = m, cheque_no = c, notes = nullif(trim(p_notes), '')
   where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_update(bigint, numeric, date, text, text, text) from anon, public;
grant execute on function public.supplier_ledger_update(bigint, numeric, date, text, text, text) to authenticated;

-- الدفع: عند اختيار "من رصيد المورد" مع "تم الدفع" يُسحب إجمالي أمر الشراء من رصيد المورد،
-- وعند إلغاء الدفع أو تغيير النوع يُعاد المبلغ إلى الرصيد.
create or replace function public.set_payment(p_kind text, p_id bigint, p_method text, p_cheque text, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; pr_id bigint; po_id bigint; po record; total numeric; done boolean := coalesce(p_paid, false);
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'pr' then
    pr_id := p_id;
    select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else
    po_id := p_id;
    select o.request_id into pr_id from purchase_orders o where o.id = p_id;
  end if;

  -- طلب شراء بدون أمر شراء: يُحفظ نوع الدفع "خصم من الرصيد" فقط، والخصم يكون عند دفع أمر الشراء
  if m = 'balance' and po_id is null and done then raise exception 'BALANCE_NEED_PO'; end if;
  if po_id is not null then
    select * into po from purchase_orders where id = po_id for update;
    perform 1 from suppliers where id = po.supplier_id for update;
    delete from supplier_ledger where order_id = po_id;  -- يُعاد أي مبلغ سُحب سابقاً لهذا الأمر
    if m = 'balance' and done then
      select coalesce(sum(quantity * coalesce(unit_price, 0)), 0) into total from purchase_order_lines where order_id = po_id;
      if total <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
      if supplier_balance_of(po.supplier_id) < total then raise exception 'INSUFFICIENT_BALANCE'; end if;
      insert into supplier_ledger (supplier_id, kind, amount, entry_date, order_id, notes)
      values (po.supplier_id, 'withdraw', round(total, 3), current_date, po_id, po.number);
    end if;
  end if;

  if pr_id is not null then
    update purchase_requests set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = po_id;
  end if;
end $$;
revoke execute on function public.set_payment(text, bigint, text, text, boolean) from anon, public;
grant execute on function public.set_payment(text, bigint, text, text, boolean) to authenticated;

