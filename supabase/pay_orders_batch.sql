-- =====================================================================
--  دفعة واحدة لعدة أوامر شراء من مورد واحد
--  تُسجَّل كلها معاً أو لا يُسجَّل منها شيء، وكل أمر يأخذ مستحقه كاملاً (بعد الخصم والمرتجع) في paid_amount
--  كأنه دُفع وحده من نافذة الدفع. أوامر الدفعة الواحدة لها نفس paid_at بالضبط.
--  p_amounts: المستحق الذي ظهر على الشاشة لكل أمر بنفس الترتيب، وإذا تغيّر أي أمر بعدها تُرفض الدفعة.
--  p_proofs: [{order, path, name}]، وملف كل أمر في مجلده proof/po/<رقم الأمر>/ حتى تبقى صلاحية قراءته كما هي.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد accounting_fixes.sql و contracting_orders_guard.sql
-- =====================================================================
create or replace function public.pay_orders(p_ids bigint[], p_amounts numeric[], p_method text, p_cheque text, p_proofs jsonb default '[]'::jsonb)
returns numeric language plpgsql security definer set search_path = public as $$
declare po record; due numeric; total numeric := 0; sup bigint; n int := 0; f jsonb;
begin
  if coalesce(cardinality(p_ids), 0) = 0 or cardinality(p_ids) > 200 or cardinality(p_ids) is distinct from cardinality(p_amounts)
     or (select count(distinct x) from unnest(p_ids) x) <> cardinality(p_ids) then raise exception 'PAY_NONE'; end if;
  if p_method is null or p_method not in ('cash', 'knet', 'cheque', 'transfer', 'link', 'balance') then raise exception 'NEED_PAY_METHOD'; end if;

  for po in select o.*, a.amount as shown from purchase_orders o join unnest(p_ids, p_amounts) a(id, amount) on a.id = o.id order by o.id for update of o loop
    if not doc_perm('po', po.id, 'pay') then raise exception 'NOT_ALLOWED'; end if;
    if n > 0 and po.supplier_id is distinct from sup then raise exception 'PAY_ONE_SUPPLIER'; end if;
    if po.paid or po.status in ('draft', 'cancelled') then raise exception 'PAY_CHANGED'; end if;
    select round(coalesce(sum(quantity * unit_price), 0) - po.discount - po_returns_value(po.id), 3) into due from purchase_order_lines where order_id = po.id;
    if due <= 0 or abs(due - coalesce(po.shown, 0)) > 0.001 then raise exception 'PAY_CHANGED'; end if;
    sup := po.supplier_id; n := n + 1; total := total + due;
    perform set_payment('po', po.id, p_method, p_cheque, true);
  end loop;
  if n <> cardinality(p_ids) then raise exception 'NOT_ALLOWED'; end if;

  for f in select * from jsonb_array_elements(coalesce(p_proofs, '[]'::jsonb)) loop
    if not coalesce((f->>'order')::bigint = any (p_ids) and starts_with(f->>'path', 'proof/po/' || (f->>'order') || '/'), false) then raise exception 'NOT_ALLOWED'; end if;
    perform edit_payment_proof('po', (f->>'order')::bigint, f->>'path', f->>'name', null);
  end loop;
  return total;
end $$;
revoke execute on function public.pay_orders(bigint[], numeric[], text, text, jsonb) from public, anon;
grant execute on function public.pay_orders(bigint[], numeric[], text, text, jsonb) to authenticated;

notify pgrst, 'reload schema';
