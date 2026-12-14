-- =====================================================================
--  رصيد المورد: صورة / ملف إثبات الدفع لكل حركة (إيداع أو سحب)
--  الملف في حاوية invoices تحت proof/sup/<رقم المورد>/
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.supplier_ledger add column if not exists proof_path text;
alter table public.supplier_ledger add column if not exists proof_name text;

create or replace function public.supplier_ledger_set_proof(p_id bigint, p_path text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  update supplier_ledger set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_set_proof(bigint, text, text) from anon, public;
grant execute on function public.supplier_ledger_set_proof(bigint, text, text) to authenticated;

-- رفع الملفات: نفس الصلاحيات السابقة + من يملك صلاحية رصيد المورد يرفع في proof/sup/
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (
    has_perm('price') or has_perm('po')
    or (name like 'warranty/%' and has_perm('buildings'))
    or (name like 'po_pdf/%' and (has_perm('receive') or has_perm('move')))
    or (name like 'rfq_pdf/%' and has_perm('rfq'))
    or (name like 'proof/sup/%' and public.can_supplier_balance())));
