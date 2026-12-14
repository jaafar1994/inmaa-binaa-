-- =====================================================================
--  رصيدنا لدى المورد (Supplier balance / prepayment)
--  ندفع مبلغاً مقدّماً للمورد (إيداع) ونسحب منه على فترات (سحب يدوي
--  أو دفع أمر شراء بنوع الدفع "من رصيد المورد"). الرصيد لا يصبح سالباً.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.supplier_ledger (
  id             bigint generated always as identity primary key,
  supplier_id    bigint not null references public.suppliers(id),
  kind           text not null check (kind in ('deposit', 'withdraw')),
  amount         numeric(14,3) not null check (amount > 0),
  entry_date     date not null default current_date,
  order_id       bigint references public.purchase_orders(id) on delete cascade, -- السحب لدفع أمر شراء
  payment_method text,          -- طريقة دفع الإيداع للمورد
  cheque_no      text,
  notes          text,
  created_by     uuid default auth.uid() references public.profiles(id),
  created_at     timestamptz not null default now()
);
create index if not exists supplier_ledger_sup_idx on public.supplier_ledger (supplier_id, entry_date, id);
create unique index if not exists supplier_ledger_order_uq on public.supplier_ledger (order_id) where order_id is not null;

-- من يرى ويعدّل الرصيد: الموردون أو أوامر الشراء أو المالية
create or replace function public.can_supplier_balance()
returns boolean language sql stable security definer set search_path = public as $$
  select has_perm('suppliers') or has_perm('po') or has_perm('finance')
$$;
revoke execute on function public.can_supplier_balance() from anon, public;
grant execute on function public.can_supplier_balance() to authenticated;

alter table public.supplier_ledger enable row level security;
drop policy if exists "read_balance" on public.supplier_ledger;
create policy "read_balance" on public.supplier_ledger for select to authenticated using (public.can_supplier_balance());
revoke all on public.supplier_ledger from anon, public, authenticated;
grant select on public.supplier_ledger to authenticated;

create or replace view public.v_supplier_balance with (security_invoker = true) as
select supplier_id,
       sum(case when kind = 'deposit' then amount else 0 end) as deposits,
       sum(case when kind = 'withdraw' then amount else 0 end) as withdrawals,
       sum(case when kind = 'deposit' then amount else -amount end) as balance
  from public.supplier_ledger group by supplier_id;
grant select on public.v_supplier_balance to authenticated;

create or replace function public.supplier_balance_of(p_supplier bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when kind = 'deposit' then amount else -amount end), 0) from supplier_ledger where supplier_id = p_supplier
$$;
revoke execute on function public.supplier_balance_of(bigint) from anon, public;

-- إضافة حركة إيداع أو سحب يدوي
create or replace function public.supplier_ledger_add(p_supplier bigint, p_kind text, p_amount numeric, p_date date,
  p_method text, p_cheque text, p_notes text)
returns bigint language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; new_id bigint;
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  if p_kind not in ('deposit', 'withdraw') then raise exception 'BAD_KIND'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
  perform 1 from suppliers where id = p_supplier for update;
  if not found then raise exception 'Supplier not found'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'withdraw' and supplier_balance_of(p_supplier) < p_amount then raise exception 'INSUFFICIENT_BALANCE'; end if;
  insert into supplier_ledger (supplier_id, kind, amount, entry_date, payment_method, cheque_no, notes)
  values (p_supplier, p_kind, round(p_amount, 3), coalesce(p_date, current_date), m, c, nullif(trim(p_notes), ''))
  returning id into new_id;
  return new_id;
end $$;
revoke execute on function public.supplier_ledger_add(bigint, text, numeric, date, text, text, text) from anon, public;
grant execute on function public.supplier_ledger_add(bigint, text, numeric, date, text, text, text) to authenticated;

-- حذف حركة (المدير فقط)، بشرط ألا يصبح الرصيد سالباً
create or replace function public.supplier_ledger_delete(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare e record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into e from supplier_ledger where id = p_id;
  if not found then return; end if;
  perform 1 from suppliers where id = e.supplier_id for update;
  if e.kind = 'deposit' and supplier_balance_of(e.supplier_id) < e.amount then raise exception 'INSUFFICIENT_BALANCE'; end if;
  if e.order_id is not null then
    -- سحب مرتبط بدفع أمر شراء: يرجع أمر الشراء "لم يتم الدفع"
    update purchase_orders set paid = false, paid_at = null where id = e.order_id;
    update purchase_requests set paid = false, paid_at = null where po_id = e.order_id;
  end if;
  delete from supplier_ledger where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_delete(bigint) from anon, public;
grant execute on function public.supplier_ledger_delete(bigint) to authenticated;

-- نوع الدفع الجديد: من رصيد المورد
alter table public.purchase_requests drop constraint if exists purchase_requests_payment_method_check;
alter table public.purchase_requests add constraint purchase_requests_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link', 'balance'));
alter table public.purchase_orders drop constraint if exists purchase_orders_payment_method_check;
alter table public.purchase_orders add constraint purchase_orders_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link', 'balance'));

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

  if m = 'balance' and po_id is null then raise exception 'BALANCE_NEED_PO'; end if;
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

-- سجل النشاط يشمل حركات رصيد المورد (ويظهر اسم المورد في الوصف)
create or replace function public.audit_row()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end;
  n jsonb := case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end;
  r jsonb;
  ch text[];
  lbl text;
  par text;
  uname text;
begin
  -- لا نحفظ صورة التوقيع نفسها (كبيرة) بل نذكر أنها تغيّرت فقط
  if o ? 'signature' then o := o || jsonb_build_object('signature', case when o->>'signature' is null then null else '[signature]' end); end if;
  if n ? 'signature' then n := n || jsonb_build_object('signature', case when n->>'signature' is null then null else '[signature]' end); end if;

  if tg_op = 'UPDATE' then
    select array_agg(k order by k) into ch
      from jsonb_object_keys(n) k
     where k not in ('last_seen_at', 'updated_at') and (n->k) is distinct from (o->k);
    if ch is null and to_jsonb(new) -> 'signature' is not distinct from to_jsonb(old) -> 'signature' then
      return null; -- لا تغيير حقيقي (مثل تحديث "آخر ظهور")
    end if;
    if ch is null then ch := array['signature']; end if;
  end if;

  r := coalesce(n, o);

  -- رقم المستند الأب للبنود
  par := case
    when r ? 'request_id' and tg_table_name = 'purchase_request_lines' then (select number from purchase_requests where id::text = r->>'request_id')
    when r ? 'order_id' then (select number from purchase_orders where id::text = r->>'order_id')
    when r ? 'rfq_id' and tg_table_name in ('rfq_lines', 'rfq_suppliers') then (select number from rfqs where id::text = r->>'rfq_id')
    when tg_table_name = 'rfq_quotes' then (select q.number from rfq_suppliers s join rfqs q on q.id = s.rfq_id where s.id::text = r->>'rfq_supplier_id')
    when tg_table_name = 'building_units' then (select coalesce(code, name_ar) from buildings where id::text = r->>'building_id')
  end;

  lbl := coalesce(
    r->>'number',
    case when r ? 'item_id' then (select coalesce(sku || ' ', '') || name_ar from items where id::text = r->>'item_id') end,
    case when r ? 'supplier_id' and tg_table_name in ('rfq_suppliers', 'supplier_items', 'supplier_ledger') then (select name from suppliers where id::text = r->>'supplier_id') end,
    case when r ? 'sku' then (r->>'sku') || ' ' || coalesce(r->>'name_ar', '') end,
    case when r ? 'code' then (r->>'code') || ' ' || coalesce(r->>'name_ar', '') end,
    r->>'name_ar', r->>'name', r->>'full_name', r->>'email', r->>'domain', r->>'unit_no');
  if par is not null and lbl is distinct from par then lbl := par || coalesce(' · ' || lbl, ''); end if;

  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();

  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, old_data, new_data)
  values (auth.uid(), uname, lower(tg_op), tg_table_name, coalesce(r->>'id', r->>'domain'), left(lbl, 200), ch, o, n);
  return null;
end $$;
drop trigger if exists trg_audit on public.supplier_ledger;
create trigger trg_audit after insert or update or delete on public.supplier_ledger
  for each row execute function public.audit_row();
