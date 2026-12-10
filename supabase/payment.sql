-- =====================================================================
--  الدفع: نوع الدفع (كاش / كي نت / شيك / تحويل بنكي) + رقم الشيك + تم الدفع
-- =====================================================================
alter table public.purchase_requests add column if not exists payment_method text;
alter table public.purchase_requests add column if not exists cheque_no      text;
alter table public.purchase_requests add column if not exists paid           boolean not null default false;
alter table public.purchase_requests add column if not exists paid_at        timestamptz;
alter table public.purchase_orders   add column if not exists payment_method text;
alter table public.purchase_orders   add column if not exists cheque_no      text;
alter table public.purchase_orders   add column if not exists paid           boolean not null default false;
alter table public.purchase_orders   add column if not exists paid_at        timestamptz;
alter table public.purchase_requests drop constraint if exists purchase_requests_payment_method_check;
alter table public.purchase_requests add constraint purchase_requests_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer'));
alter table public.purchase_orders drop constraint if exists purchase_orders_payment_method_check;
alter table public.purchase_orders add constraint purchase_orders_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer'));

-- POs issued from a request inherit unit, type, invoice and payment
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
    new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
    new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
    new.payment_method := coalesce(new.payment_method, pr.payment_method);
    new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
    if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
  end if;
  return new;
end $$;

-- Payment can be set by purchasing/admin at any stage; a request and its PO stay in step
create or replace function public.set_payment(p_kind text, p_id bigint, p_method text, p_cheque text, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; pr_id bigint; po_id bigint;
begin
  if not has_role(array['admin','purchasing']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'pr' then
    pr_id := p_id;
    select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else
    po_id := p_id;
    select o.request_id into pr_id from purchase_orders o where o.id = p_id;
  end if;
  if pr_id is not null then
    update purchase_requests set payment_method = m, cheque_no = c,
      paid_at = case when coalesce(p_paid, false) then coalesce(case when paid then paid_at end, now()) end,
      paid = coalesce(p_paid, false)
     where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set payment_method = m, cheque_no = c,
      paid_at = case when coalesce(p_paid, false) then coalesce(case when paid then paid_at end, now()) end,
      paid = coalesce(p_paid, false)
     where id = po_id;
  end if;
end $$;
revoke execute on function public.set_payment(text, bigint, text, text, boolean) from anon, public;
grant execute on function public.set_payment(text, bigint, text, text, boolean) to authenticated;
