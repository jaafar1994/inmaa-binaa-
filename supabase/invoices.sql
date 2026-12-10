-- =====================================================================
--  فاتورة المورد: رقم الفاتورة + ملف الفاتورة (Supabase Storage, private)
-- =====================================================================
alter table public.purchase_requests add column if not exists invoice_no   text;
alter table public.purchase_requests add column if not exists invoice_path text;
alter table public.purchase_requests add column if not exists invoice_name text;
alter table public.purchase_orders   add column if not exists invoice_no   text;
alter table public.purchase_orders   add column if not exists invoice_path text;
alter table public.purchase_orders   add column if not exists invoice_name text;

-- POs issued from a request inherit its unit, type and invoice
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select unit_id, request_type, invoice_no, invoice_path, invoice_name into pr from purchase_requests where id = new.request_id;
    new.unit_id      := coalesce(new.unit_id, pr.unit_id);
    new.request_type := coalesce(new.request_type, pr.request_type);
    new.invoice_no   := coalesce(new.invoice_no, pr.invoice_no);
    new.invoice_path := coalesce(new.invoice_path, pr.invoice_path);
    new.invoice_name := coalesce(new.invoice_name, pr.invoice_name);
  end if;
  return new;
end $$;

-- admin can set the invoice on any request / order
create or replace function public.admin_set_invoice(p_kind text, p_id bigint, p_no text, p_path text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    update purchase_requests set invoice_no = nullif(trim(p_no), ''), invoice_path = nullif(p_path, ''), invoice_name = nullif(p_name, '') where id = p_id;
  elsif p_kind = 'po' then
    update purchase_orders set invoice_no = nullif(trim(p_no), ''), invoice_path = nullif(p_path, ''), invoice_name = nullif(p_name, '') where id = p_id;
  end if;
end $$;
revoke execute on function public.admin_set_invoice(text, bigint, text, text, text) from anon, public;
grant execute on function public.admin_set_invoice(text, bigint, text, text, text) to authenticated;
