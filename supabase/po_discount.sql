-- =====================================================================
--  خصم المورد على أمر الشراء (مبلغ بالدينار على الأمر كله)
--  الصافي = إجمالي البنود − الخصم، ويُستخدم في الدفع من رصيد المورد وفي تصدير التكاليف.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists discount numeric(14,3) not null default 0;
do $$ begin
  alter table public.purchase_orders add constraint purchase_orders_discount_check check (discount >= 0);
exception when duplicate_object then null; end $$;

-- حفظ الخصم: مدير المشتريات (أو المدير) في أي مرحلة ما عدا الملغي.
-- لا يزيد عن إجمالي البنود، ولا يتغيّر بعد الدفع من رصيد المورد (ألغِ الدفع أولاً).
create or replace function public.set_po_discount(p_id bigint, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare po record; total numeric; d numeric := round(coalesce(p_amount, 0), 3);
begin
  if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if d = po.discount then return; end if;
  if po.status = 'cancelled' then raise exception 'NOT_ALLOWED'; end if;
  if d < 0 then raise exception 'DISCOUNT_INVALID'; end if;
  select coalesce(sum(quantity * unit_price), 0) into total from purchase_order_lines where order_id = p_id;
  if d > round(total, 3) then raise exception 'DISCOUNT_OVER_TOTAL'; end if;
  if po.paid and po.payment_method = 'balance' then raise exception 'DISCOUNT_PAID_BALANCE'; end if;
  update purchase_orders set discount = d where id = p_id;
end $$;
revoke execute on function public.set_po_discount(bigint, numeric) from anon, public;
grant execute on function public.set_po_discount(bigint, numeric) to authenticated;

-- الدفع من رصيد المورد: يُسحب الصافي بعد الخصم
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
      select coalesce(sum(quantity * coalesce(unit_price, 0)), 0) - coalesce(po.discount, 0) into total from purchase_order_lines where order_id = po_id;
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

-- تصدير نظام التكاليف (إن كان الربط مفعّلاً): عمود discount = المرتجعات + خصم المورد
do $do$ begin
  if to_regclass('public.costing_export_secret') is null then return; end if;
  execute $fn$
create or replace function public.export_expenses_for_costing(p_token text)
returns table (
  id bigint, ref text, exp_date date, building text, unit text, kind text, category text, vendor text,
  description text, invoice_no text, amount numeric, discount numeric, items jsonb,
  purchase_id bigint, pay_method text, created_at timestamptz,
  entered_by text, approved_by text, notes text
)
language plpgsql stable security definer set search_path = public as $$
begin
  if p_token is null or p_token is distinct from (select s.token from public.costing_export_secret s where s.id = 1) then
    raise exception 'invalid token';
  end if;
  return query
  with lines as (
    select l.order_id, l.item_id, l.quantity, l.unit_price, l.unit,
           l.quantity * l.unit_price as value,
           i.name_ar as item_name, c.name_ar as cat_name
      from public.purchase_order_lines l
      join public.items i on i.id = l.item_id
      left join public.categories c on c.id = i.category_id
  ),
  ret as (
    select r.order_id, sum(rl.quantity * rl.unit_price) as value
      from public.purchase_returns r join public.purchase_return_lines rl on rl.return_id = r.id
     group by r.order_id
  )
  select 10000000000 + o.id,
         o.number,
         coalesce((o.paid_at at time zone 'Asia/Kuwait')::date, o.order_date),
         coalesce(b.name_ar, w.name_ar),
         bu.unit_no,
         'items'::text,
         (select l.cat_name from lines l where l.order_id = o.id and l.cat_name is not null
            group by l.cat_name order by sum(l.value) desc limit 1),
         s.name,
         'أمر شراء ' || coalesce(o.number, o.id::text),
         o.invoice_no,
         round((select sum(l.value) from lines l where l.order_id = o.id), 3),
         round(coalesce(ret.value, 0) + coalesce(o.discount, 0), 3),
         (select jsonb_agg(jsonb_build_object('item', l.item_name, 'category', l.cat_name, 'qty', l.quantity,
                   'unit', l.unit, 'price', l.unit_price, 'total', round(l.value, 3)) order by l.value desc)
            from lines l where l.order_id = o.id),
         null::bigint,
         o.payment_method,
         o.created_at,
         coalesce(pc.full_name, pc.email),
         coalesce(pa.full_name, pa.email),
         o.notes
    from public.purchase_orders o
    join public.warehouses w on w.id = o.warehouse_id
    left join public.buildings b on b.warehouse_id = o.warehouse_id
    left join public.building_units bu on bu.id = o.unit_id
    left join public.suppliers s on s.id = o.supplier_id
    left join ret on ret.order_id = o.id
    left join public.profiles pc on pc.id = o.created_by
    left join public.profiles pa on pa.id = o.approved_by
   where o.paid and o.status <> 'cancelled'
     and exists (select 1 from lines l where l.order_id = o.id and l.value > 0)
   order by 1;
end $$;
$fn$;
end $do$;
