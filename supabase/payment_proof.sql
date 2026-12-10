-- =====================================================================
--  إثبات الدفع (ملف) — يُحفظ في مجلد invoices الخاص
-- =====================================================================
alter table public.purchase_requests add column if not exists proof_path text;
alter table public.purchase_requests add column if not exists proof_name text;
alter table public.purchase_orders   add column if not exists proof_path text;
alter table public.purchase_orders   add column if not exists proof_name text;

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
    new.proof_path     := coalesce(new.proof_path, pr.proof_path);
    new.proof_name     := coalesce(new.proof_name, pr.proof_name);
    if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
  end if;
  return new;
end $$;

-- purchasing/admin attach the proof at any stage; request and PO stay in step
create or replace function public.set_payment_proof(p_kind text, p_id bigint, p_path text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare pr_id bigint; po_id bigint;
begin
  if not has_role(array['admin','purchasing']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then pr_id := p_id; select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else po_id := p_id; select o.request_id into pr_id from purchase_orders o where o.id = p_id; end if;
  if pr_id is not null then update purchase_requests set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = pr_id; end if;
  if po_id is not null then update purchase_orders set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = po_id; end if;
end $$;
revoke execute on function public.set_payment_proof(text, bigint, text, text) from anon, public;
grant execute on function public.set_payment_proof(text, bigint, text, text) to authenticated;
