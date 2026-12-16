-- =====================================================================
--  فواتير المشتريات + المطابقة الثلاثية (3-Way Matching)
--  تُسجَّل فاتورة المورد على أمر شراء، وتُطابق تلقائياً بنداً بنداً مع:
--    (1) أمر الشراء: الكمية المطلوبة وسعر الوحدة
--    (2) الاستلام: الكمية المستلمة فعلاً (ناقص المرتجع غير المرتبط بفاتورة)
--    (3) الفاتورة: الكمية والسعر والإجمالي المكتوب على الفاتورة
--  الفاتورة المطابقة تُعتمد تلقائياً، والمختلفة تبقى "بانتظار الاعتماد"
--  ولا يُسمح بدفع أمر الشراء حتى تُعتمد أو تُرفض.
--  رقم فاتورة المورد لا يتكرر لنفس المورد (منع الفواتير المكررة).
--  فاتورة المرتجع (RET) يمكن ربطها بفاتورة المشتريات كإشعار دائن.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.purchase_invoices (
  id             bigint generated always as identity primary key,
  number         text unique,                                   -- PINV-2026-00001
  order_id       bigint not null references public.purchase_orders(id) on delete cascade,
  supplier_id    bigint not null references public.suppliers(id),
  supplier_invoice_no text not null,                            -- رقم فاتورة المورد
  invoice_date   date not null default current_date,
  due_date       date,
  total          numeric(14,3) not null check (total >= 0),     -- الإجمالي المكتوب على الفاتورة
  lines_total    numeric(14,3) not null default 0,              -- مجموع البنود (كمية × سعر)
  status         text not null default 'pending' check (status in ('matched', 'pending', 'approved', 'rejected')),
  flags          text[] not null default '{}',                  -- اختلافات على مستوى الفاتورة (total)
  file_path      text,
  file_name      text,
  notes          text,
  decided_by     uuid references public.profiles(id),
  decided_at     timestamptz,
  decision_note  text,
  matched_at     timestamptz,
  created_by     uuid default auth.uid() references public.profiles(id),
  created_at     timestamptz not null default now()
);
create index if not exists purchase_invoices_order_idx on public.purchase_invoices(order_id);
create index if not exists purchase_invoices_status_idx on public.purchase_invoices(status);
-- منع تكرار رقم فاتورة المورد (عدا المرفوضة)
create unique index if not exists purchase_invoices_sup_no_uq
  on public.purchase_invoices (supplier_id, lower(btrim(supplier_invoice_no))) where status <> 'rejected';

create table if not exists public.purchase_invoice_lines (
  id             bigint generated always as identity primary key,
  invoice_id     bigint not null references public.purchase_invoices(id) on delete cascade,
  po_line_id     bigint references public.purchase_order_lines(id) on delete set null,
  item_id        bigint not null references public.items(id),
  quantity       numeric(14,3) not null check (quantity > 0),
  unit_price     numeric(14,3) not null check (unit_price >= 0),
  unit           text,
  -- لقطة المطابقة
  po_qty         numeric(14,3),     -- الكمية في أمر الشراء
  po_price       numeric(14,3),     -- السعر في أمر الشراء
  received_qty   numeric(14,3),     -- المستلم الصافي (المستلم − المرتجع غير المرتبط بفاتورة)
  billed_before  numeric(14,3),     -- ما سبقت فوترته في فواتير أخرى
  flags          text[] not null default '{}'   -- over_po | over_received | price
);
create index if not exists purchase_invoice_lines_inv_idx on public.purchase_invoice_lines(invoice_id);
create index if not exists purchase_invoice_lines_pol_idx on public.purchase_invoice_lines(po_line_id);

drop trigger if exists trg_pinv_number on public.purchase_invoices;
create trigger trg_pinv_number before insert on public.purchase_invoices
  for each row execute function public.set_doc_number('PINV');

-- فاتورة المرتجع يمكن أن ترتبط بفاتورة مشتريات (إشعار دائن)
alter table public.purchase_returns add column if not exists invoice_id bigint references public.purchase_invoices(id) on delete set null;
create index if not exists purchase_returns_invoice_idx on public.purchase_returns(invoice_id);

-- القراءة لمن يرى أوامر الشراء؛ الإضافة والتعديل فقط عبر الدوال
alter table public.purchase_invoices enable row level security;
alter table public.purchase_invoice_lines enable row level security;
drop policy if exists "read_pinv" on public.purchase_invoices;
create policy "read_pinv" on public.purchase_invoices for select to authenticated using (public.has_perm('view_orders'));
drop policy if exists "read_pinv" on public.purchase_invoice_lines;
create policy "read_pinv" on public.purchase_invoice_lines for select to authenticated using (public.has_perm('view_orders'));
revoke all on public.purchase_invoices, public.purchase_invoice_lines from anon, public, authenticated;
grant select on public.purchase_invoices, public.purchase_invoice_lines to authenticated;

-- ---------- المطابقة (داخلية) ----------
-- تحسب لكل بند: الكمية التراكمية المفوترة مقابل أمر الشراء والمستلم، والسعر مقابل سعر أمر الشراء،
-- ثم الإجمالي. تُغيّر الحالة فقط إذا كانت "مطابقة" أو "بانتظار الاعتماد".
create or replace function public.pinv_match(p_id bigint)
returns text language plpgsql security definer set search_path = public as $$
declare inv record; l record; pol record; bb numeric; ret_free numeric; fl text[]; hdr text[] := '{}'; any_flag boolean := false; ltot numeric;
begin
  select * into inv from purchase_invoices where id = p_id for update;
  if not found then return null; end if;

  for l in select * from purchase_invoice_lines where invoice_id = p_id loop
    fl := '{}';
    select * into pol from purchase_order_lines where id = l.po_line_id;
    if not found then
      fl := array['over_po'];
    else
      -- فواتير أخرى غير مرفوضة لنفس البند
      select coalesce(sum(x.quantity), 0) into bb
        from purchase_invoice_lines x join purchase_invoices i on i.id = x.invoice_id
       where x.po_line_id = pol.id and i.id <> p_id and i.status <> 'rejected';
      -- المرتجع غير المرتبط بفاتورة يُنقص المستلم القابل للفوترة
      select coalesce(sum(rl.quantity), 0) into ret_free
        from purchase_return_lines rl join purchase_returns r on r.id = rl.return_id
       where rl.po_line_id = pol.id and r.invoice_id is null;
      if bb + l.quantity > pol.quantity then fl := fl || 'over_po'::text; end if;
      if bb + l.quantity > pol.received_qty - ret_free then fl := fl || 'over_received'::text; end if;
      if round(l.unit_price, 3) <> round(pol.unit_price, 3) then fl := fl || 'price'::text; end if;
      update purchase_invoice_lines
         set po_qty = pol.quantity, po_price = pol.unit_price, received_qty = pol.received_qty - ret_free,
             billed_before = bb, flags = fl
       where id = l.id;
    end if;
    if cardinality(fl) > 0 then
      any_flag := true;
      if pol.id is null then update purchase_invoice_lines set flags = fl where id = l.id; end if;
    end if;
  end loop;

  select coalesce(round(sum(quantity * unit_price), 3), 0) into ltot from purchase_invoice_lines where invoice_id = p_id;
  if round(inv.total, 3) <> ltot then hdr := array['total']; any_flag := true; end if;

  update purchase_invoices
     set lines_total = ltot, flags = hdr, matched_at = now(),
         status = case when status in ('matched', 'pending') then case when any_flag then 'pending' else 'matched' end else status end
   where id = p_id;
  return (select status from purchase_invoices where id = p_id);
end $$;
revoke execute on function public.pinv_match(bigint) from anon, public, authenticated;

-- ---------- تسجيل فاتورة: p_lines = [{ "line_id": 1, "qty": 2, "price": 1.250 }, ...] ----------
create or replace function public.create_purchase_invoice(p_order bigint, p_inv_no text, p_date date, p_due date,
  p_total numeric, p_notes text, p_lines jsonb, p_path text default null, p_name text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare po record; l record; x jsonb; i_id bigint; i_no text; qty numeric; pr numeric; n int := 0; st text; who uuid := auth.uid();
begin
  if not (has_perm('po') or has_perm('finance')) then raise exception 'NOT_ALLOWED'; end if;
  if nullif(btrim(p_inv_no), '') is null then raise exception 'NEED_INVOICE_NO'; end if;
  if p_total is null or p_total < 0 then raise exception 'AMOUNT_POSITIVE'; end if;
  select * into po from purchase_orders where id = p_order for update;
  if not found then raise exception 'PO not found'; end if;
  if po.status not in ('approved', 'sent', 'partially_received', 'received') then raise exception 'PO_NOT_INVOICEABLE'; end if;
  if exists (select 1 from purchase_invoices where supplier_id = po.supplier_id and status <> 'rejected'
              and lower(btrim(supplier_invoice_no)) = lower(btrim(p_inv_no))) then
    raise exception 'DUP_INVOICE';
  end if;

  insert into purchase_invoices (order_id, supplier_id, supplier_invoice_no, invoice_date, due_date, total, notes, file_path, file_name)
  values (po.id, po.supplier_id, btrim(p_inv_no), coalesce(p_date, current_date), p_due, round(p_total, 3),
          nullif(btrim(p_notes), ''), nullif(p_path, ''), nullif(p_name, ''))
  returning id, number into i_id, i_no;

  for x in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    qty := nullif(x->>'qty', '')::numeric;
    if qty is null or qty <= 0 then continue; end if;
    select * into l from purchase_order_lines where id = (x->>'line_id')::bigint and order_id = po.id;
    if not found then raise exception 'PO line not found'; end if;
    pr := coalesce(nullif(x->>'price', '')::numeric, l.unit_price);
    if pr < 0 then raise exception 'AMOUNT_POSITIVE'; end if;
    insert into purchase_invoice_lines (invoice_id, po_line_id, item_id, quantity, unit_price, unit)
    values (i_id, l.id, l.item_id, round(qty, 3), round(pr, 3), l.unit);
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'NO_LINES'; end if;

  st := pinv_match(i_id);

  -- رقم الفاتورة وملفها في أمر الشراء (إذا كانا فارغين)
  update purchase_orders set invoice_no = coalesce(invoice_no, btrim(p_inv_no)),
         invoice_path = coalesce(invoice_path, nullif(p_path, '')), invoice_name = coalesce(invoice_name, nullif(p_name, ''))
   where id = po.id and (invoice_no is null or invoice_path is null);

  if st = 'pending' then
    perform notify_roles(array['general_manager', 'finance'], who, 'pinv_mismatch',
      'فاتورة مشتريات غير مطابقة بانتظار الاعتماد: ' || i_no, 'Purchase invoice mismatch awaiting approval: ' || i_no,
      po.number || ' · ' || btrim(p_inv_no), '#/invoices/' || i_id);
  end if;
  return i_id;
end $$;
revoke execute on function public.create_purchase_invoice(bigint, text, date, date, numeric, text, jsonb, text, text) from anon, public;
grant execute on function public.create_purchase_invoice(bigint, text, date, date, numeric, text, jsonb, text, text) to authenticated;

-- ---------- إعادة المطابقة (للفواتير بانتظار الاعتماد) ----------
create or replace function public.purchase_invoice_rematch(p_id bigint)
returns text language plpgsql security definer set search_path = public as $$
begin
  if not (has_perm('po') or has_perm('finance') or has_perm('approve')) then raise exception 'NOT_ALLOWED'; end if;
  return pinv_match(p_id);
end $$;
revoke execute on function public.purchase_invoice_rematch(bigint) from anon, public;
grant execute on function public.purchase_invoice_rematch(bigint) to authenticated;

-- ---------- اعتماد أو رفض فاتورة غير مطابقة (السبب إلزامي، ولا يعتمد من سجّلها) ----------
create or replace function public.purchase_invoice_decide(p_id bigint, p_action text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare inv record;
begin
  if not (has_perm('approve') or has_perm('finance')) then raise exception 'NOT_ALLOWED'; end if;
  if p_action not in ('approve', 'reject') then raise exception 'INVALID_STATUS'; end if;
  if nullif(btrim(p_note), '') is null then raise exception 'NEED_COMMENT'; end if;
  select * into inv from purchase_invoices where id = p_id for update;
  if not found then raise exception 'Invoice not found'; end if;
  if inv.status <> 'pending' then raise exception 'INVALID_STATUS'; end if;
  if inv.created_by = auth.uid() and not has_role(array['admin']::text[]) then raise exception 'SELF_APPROVE'; end if;
  if p_action = 'reject' and exists (select 1 from purchase_returns where invoice_id = p_id) then raise exception 'PINV_HAS_RETURNS'; end if;
  update purchase_invoices set status = case when p_action = 'approve' then 'approved' else 'rejected' end,
         decided_by = auth.uid(), decided_at = now(), decision_note = btrim(p_note)
   where id = p_id;
  perform notify_users(array[inv.created_by], 'pinv_' || p_action,
    case when p_action = 'approve' then 'اعتُمدت فاتورة المشتريات ' else 'رُفضت فاتورة المشتريات ' end || inv.number,
    case when p_action = 'approve' then 'Purchase invoice approved ' else 'Purchase invoice rejected ' end || inv.number,
    btrim(p_note), '#/invoices/' || p_id);
end $$;
revoke execute on function public.purchase_invoice_decide(bigint, text, text) from anon, public;
grant execute on function public.purchase_invoice_decide(bigint, text, text) to authenticated;

-- ---------- حذف فاتورة (المدير فقط). المرتجعات المرتبطة تبقى وتنفك عن الفاتورة ----------
create or replace function public.purchase_invoice_delete(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  delete from purchase_invoices where id = p_id;
end $$;
revoke execute on function public.purchase_invoice_delete(bigint) from anon, public;
grant execute on function public.purchase_invoice_delete(bigint) to authenticated;

-- ---------- الاستلام يعيد مطابقة الفواتير المعلّقة تلقائياً ----------
create or replace function public.pinv_rematch_on_receive()
returns trigger language plpgsql security definer set search_path = public as $$
declare r record;
begin
  for r in select distinct i.id from purchase_invoices i join purchase_invoice_lines x on x.invoice_id = i.id
            where x.po_line_id = new.id and i.status = 'pending' loop
    perform pinv_match(r.id);
  end loop;
  return null;
end $$;
revoke execute on function public.pinv_rematch_on_receive() from anon, public, authenticated;
drop trigger if exists trg_pinv_rematch on public.purchase_order_lines;
create trigger trg_pinv_rematch after update of received_qty, quantity, unit_price on public.purchase_order_lines
  for each row execute function public.pinv_rematch_on_receive();

-- ---------- فاتورة المرتجع: ربط اختياري بفاتورة المشتريات ----------
-- عند الربط: رقم الفاتورة في المرتجع = رقم فاتورة المورد، والكمية المرتجعة لا تتجاوز المفوتر في هذه الفاتورة
drop function if exists public.create_purchase_return(bigint, date, text, jsonb);
create or replace function public.create_purchase_return(p_order bigint, p_date date, p_notes text, p_lines jsonb, p_invoice bigint default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare po record; inv record; l record; x jsonb; r_id bigint; r_no text; done numeric; billed numeric; ret_inv numeric; qty numeric; n int := 0; inv_no text;
begin
  if not (has_perm('po') or has_perm('receive')) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_order for update;
  if not found then raise exception 'PO not found'; end if;
  inv_no := po.invoice_no;
  if p_invoice is not null then
    select * into inv from purchase_invoices where id = p_invoice and order_id = po.id for update;
    if not found then raise exception 'Invoice not found'; end if;
    if inv.status = 'rejected' then raise exception 'INVALID_STATUS'; end if;
    inv_no := inv.supplier_invoice_no;
  end if;

  insert into purchase_returns (order_id, supplier_id, warehouse_id, invoice_no, invoice_id, return_date, notes)
  values (po.id, po.supplier_id, po.warehouse_id, inv_no, p_invoice, coalesce(p_date, current_date), nullif(trim(p_notes), ''))
  returning id, number into r_id, r_no;

  for x in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    qty := nullif(x->>'qty', '')::numeric;
    if qty is null or qty <= 0 then continue; end if;
    select * into l from purchase_order_lines where id = (x->>'line_id')::bigint and order_id = po.id for update;
    if not found then raise exception 'PO line not found'; end if;
    select coalesce(sum(quantity), 0) into done from purchase_return_lines where po_line_id = l.id;
    if qty > l.received_qty - done then raise exception 'OVER_RETURN'; end if;
    if p_invoice is not null then
      select coalesce(sum(quantity), 0) into billed from purchase_invoice_lines where invoice_id = p_invoice and po_line_id = l.id;
      select coalesce(sum(rl.quantity), 0) into ret_inv from purchase_return_lines rl join purchase_returns r on r.id = rl.return_id
       where r.invoice_id = p_invoice and rl.po_line_id = l.id and r.id <> r_id;
      if qty > billed - ret_inv then raise exception 'OVER_RETURN'; end if;
    end if;

    insert into purchase_return_lines (return_id, po_line_id, item_id, quantity, unit_price, unit)
    values (r_id, l.id, l.item_id, qty, l.unit_price, l.unit);
    if not po.direct_unit then  -- مرتجع طلب الوحدة لا يمس المخزن
      insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
      values ('return_out', l.item_id, po.warehouse_id, -qty, l.unit_price, 'po_return', po.id,
              r_no || ' · ' || po.number || coalesce(' · ' || inv_no, ''));
    end if;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'NO_LINES'; end if;
  return r_id;
end $$;
revoke execute on function public.create_purchase_return(bigint, date, text, jsonb, bigint) from anon, public;
grant execute on function public.create_purchase_return(bigint, date, text, jsonb, bigint) to authenticated;

-- ---------- الدفع: لا يُدفع أمر شراء عليه فاتورة غير مطابقة لم تُعتمد ----------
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
  if m = 'balance' and po_id is null and done then raise exception 'BALANCE_NEED_PO'; end if;
  if po_id is not null then
    select * into po from purchase_orders where id = po_id for update;
    if done and not po.paid and exists (select 1 from purchase_invoices where order_id = po_id and status = 'pending') then
      raise exception 'INVOICE_PENDING';
    end if;
    perform 1 from suppliers where id = po.supplier_id for update;
    delete from supplier_ledger where order_id = po_id;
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

-- ---------- رفع ملف الفاتورة: المالية أيضاً ترفع في pinv/ ----------
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (
    has_perm('price') or has_perm('po')
    or (name like 'warranty/%' and has_perm('buildings'))
    or (name like 'po_pdf/%' and (has_perm('receive') or has_perm('move')))
    or (name like 'rfq_pdf/%' and has_perm('rfq'))
    or (name like 'proof/sup/%' and public.can_supplier_balance())
    or (name like 'pinv/%' and has_perm('finance'))));

-- ---------- سجل النشاط: الجداول الجديدة، والبنود تظهر برقم الفاتورة ----------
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
  if o ? 'signature' then o := o || jsonb_build_object('signature', case when o->>'signature' is null then null else '[signature]' end); end if;
  if n ? 'signature' then n := n || jsonb_build_object('signature', case when n->>'signature' is null then null else '[signature]' end); end if;
  if tg_op = 'UPDATE' then
    select array_agg(k order by k) into ch
      from jsonb_object_keys(n) k
     where k not in ('last_seen_at', 'updated_at', 'matched_at') and (n->k) is distinct from (o->k);
    if ch is null and to_jsonb(new) -> 'signature' is not distinct from to_jsonb(old) -> 'signature' then
      return null;
    end if;
    if ch is null then ch := array['signature']; end if;
  end if;
  r := coalesce(n, o);
  par := case
    when r ? 'request_id' and tg_table_name = 'purchase_request_lines' then (select number from purchase_requests where id::text = r->>'request_id')
    when tg_table_name = 'purchase_invoice_lines' then (select number from purchase_invoices where id::text = r->>'invoice_id')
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
revoke execute on function public.audit_row() from authenticated, anon, public;

drop trigger if exists trg_audit on public.purchase_invoices;
create trigger trg_audit after insert or update or delete on public.purchase_invoices
  for each row execute function public.audit_row();
drop trigger if exists trg_audit on public.purchase_invoice_lines;
create trigger trg_audit after insert or update or delete on public.purchase_invoice_lines
  for each row execute function public.audit_row();

