-- =====================================================================
--  إثبات الدفع: أكثر من ملف (طلب الشراء، أمر الشراء، حركة رصيد المورد)
--  العمود proof_files قائمة [{path, name}]، ويبقى proof_path / proof_name = أول ملف
--  لا يحذف أي بيانات (الملفات القديمة تُنقل للقائمة)، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists proof_files jsonb not null default '[]'::jsonb;
alter table public.purchase_orders   add column if not exists proof_files jsonb not null default '[]'::jsonb;
alter table public.supplier_ledger   add column if not exists proof_files jsonb not null default '[]'::jsonb;

update public.purchase_requests set proof_files = jsonb_build_array(jsonb_build_object('path', proof_path, 'name', proof_name))
 where proof_path is not null and proof_files = '[]'::jsonb;
update public.purchase_orders set proof_files = jsonb_build_array(jsonb_build_object('path', proof_path, 'name', proof_name))
 where proof_path is not null and proof_files = '[]'::jsonb;
update public.supplier_ledger set proof_files = jsonb_build_array(jsonb_build_object('path', proof_path, 'name', proof_name))
 where proof_path is not null and proof_files = '[]'::jsonb;

-- list after adding (p_add) or removing (p_remove) one file
create or replace function public.proof_list_edit(cur jsonb, p_add text, p_name text, p_remove text)
returns jsonb language sql immutable set search_path = public as $$
  select case
    when nullif(p_add, '') is not null then
      case when exists (select 1 from jsonb_array_elements(coalesce(cur, '[]'::jsonb)) e where e->>'path' = p_add) then coalesce(cur, '[]'::jsonb)
      else coalesce(cur, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('path', p_add, 'name', nullif(p_name, ''))) end
    else coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(coalesce(cur, '[]'::jsonb)) with ordinality t(e, i)
                    where e->>'path' is distinct from p_remove), '[]'::jsonb)
  end
$$;
revoke execute on function public.proof_list_edit(jsonb, text, text, text) from anon, public;

-- طلب الشراء / أمر الشراء: إضافة ملف أو إزالته من القائمة (الطلب وأمره يبقيان متطابقين)
create or replace function public.edit_payment_proof(p_kind text, p_id bigint, p_add text, p_name text, p_remove text)
returns void language plpgsql security definer set search_path = public as $$
declare pr_id bigint; po_id bigint;
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then pr_id := p_id; select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else po_id := p_id; select o.request_id into pr_id from purchase_orders o where o.id = p_id; end if;
  if pr_id is not null then
    update purchase_requests set proof_files = proof_list_edit(proof_files, p_add, p_name, p_remove) where id = pr_id;
    update purchase_requests set proof_path = proof_files->0->>'path', proof_name = proof_files->0->>'name' where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set proof_files = proof_list_edit(proof_files, p_add, p_name, p_remove) where id = po_id;
    update purchase_orders set proof_path = proof_files->0->>'path', proof_name = proof_files->0->>'name' where id = po_id;
  end if;
end $$;
revoke execute on function public.edit_payment_proof(text, bigint, text, text, text) from anon, public;
grant execute on function public.edit_payment_proof(text, bigint, text, text, text) to authenticated;

-- رصيد المورد: إضافة ملف أو إزالته من حركة
create or replace function public.supplier_ledger_edit_proof(p_id bigint, p_add text, p_name text, p_remove text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  update supplier_ledger set proof_files = proof_list_edit(proof_files, p_add, p_name, p_remove) where id = p_id;
  update supplier_ledger set proof_path = proof_files->0->>'path', proof_name = proof_files->0->>'name' where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_edit_proof(bigint, text, text, text) from anon, public;
grant execute on function public.supplier_ledger_edit_proof(bigint, text, text, text) to authenticated;

-- أمر الشراء يرث من الطلب الوحدة والنوع، والفاتورة والدفع (وكل ملفات الإثبات) لأمر مورد الطلب فقط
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
