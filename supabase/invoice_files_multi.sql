-- =====================================================================
--  فاتورة المورد: أكثر من ملف (طلب الشراء وأمر الشراء)
--  العمود invoice_files قائمة [{path, name}]، ويبقى invoice_path / invoice_name = أول ملف
--  لا يحذف أي بيانات (الملفات القديمة تُنقل للقائمة)، ويمكن تشغيله أكثر من مرة.
--  يعتمد على الدالة proof_list_edit من payment_proof_multi.sql
-- =====================================================================
alter table public.purchase_requests add column if not exists invoice_files jsonb not null default '[]'::jsonb;
alter table public.purchase_orders   add column if not exists invoice_files jsonb not null default '[]'::jsonb;

update public.purchase_requests set invoice_files = jsonb_build_array(jsonb_build_object('path', invoice_path, 'name', invoice_name))
 where invoice_path is not null and invoice_files = '[]'::jsonb;
update public.purchase_orders set invoice_files = jsonb_build_array(jsonb_build_object('path', invoice_path, 'name', invoice_name))
 where invoice_path is not null and invoice_files = '[]'::jsonb;

-- إضافة ملف فاتورة أو إزالته (من يسعّر الطلب، أو من يملك أوامر الشراء، أو المدير)
create or replace function public.edit_invoice_files(p_kind text, p_id bigint, p_add text, p_name text, p_remove text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    update purchase_requests set invoice_files = proof_list_edit(invoice_files, p_add, p_name, p_remove) where id = p_id;
    update purchase_requests set invoice_path = invoice_files->0->>'path', invoice_name = invoice_files->0->>'name' where id = p_id;
  elsif p_kind = 'po' then
    update purchase_orders set invoice_files = proof_list_edit(invoice_files, p_add, p_name, p_remove) where id = p_id;
    update purchase_orders set invoice_path = invoice_files->0->>'path', invoice_name = invoice_files->0->>'name' where id = p_id;
  end if;
end $$;
revoke execute on function public.edit_invoice_files(text, bigint, text, text, text) from anon, public;
grant execute on function public.edit_invoice_files(text, bigint, text, text, text) to authenticated;

-- أمر الشراء يرث من الطلب الوحدة والنوع، والفاتورة (كل ملفاتها) والدفع (كل ملفات الإثبات) لأمر مورد الطلب فقط
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    if pr.supplier_id is null or new.supplier_id = pr.supplier_id then
      new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
      new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
      new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
      if coalesce(new.invoice_files, '[]'::jsonb) = '[]'::jsonb then new.invoice_files := coalesce(pr.invoice_files, '[]'::jsonb); end if;
      new.payment_method := coalesce(new.payment_method, pr.payment_method);
      new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
      new.proof_path     := coalesce(new.proof_path, pr.proof_path);
      new.proof_name     := coalesce(new.proof_name, pr.proof_name);
      if coalesce(new.proof_files, '[]'::jsonb) = '[]'::jsonb then new.proof_files := coalesce(pr.proof_files, '[]'::jsonb); end if;
      if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_unit() from anon, public, authenticated;
