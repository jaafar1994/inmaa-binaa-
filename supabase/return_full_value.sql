-- =====================================================================
--  المرتجع بقيمة الصنف الفعلية (٣١ ديسمبر ٢٠٢٦)
--  قيمة فاتورة المرتجع = الكمية المرتجعة × سعر الصنف في أمر الشراء، ولا يُطرح منها خصم المورد.
--  الخصم يبقى على أمر الشراء وحده. وتتبع هذه القيمة: المستحق ورصيد المورد وكشف الحساب والمصروف والميزانية والتقارير.
--  العمود purchase_returns.discount يبقى لأن الموقع والنسخ الاحتياطي يقرآنه، وقيمته صفر دائماً.
--  يصحح المرتجعات السابقة غير المدفوعة من رصيد المورد، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد accounting_fixes.sql
-- =====================================================================
do $$
declare d text := pg_get_functiondef('public.create_purchase_return(bigint,date,text,jsonb)'::regprocedure);
        old_ text := $a$  update purchase_returns set discount = po_return_discount(r_id) where id = r_id;
$a$;
begin
  if position('po_return_discount' in d) > 0 then
    if position(old_ in d) = 0 then raise exception 'NOT_FOUND in create_purchase_return'; end if;
    execute replace(d, old_, '');
  end if;
end $$;
drop function if exists public.po_return_discount(bigint);

-- المدفوع من رصيد المورد: ما عاد إلى الرصيد سابقاً محفوظ في supplier_ledger، فلا يُصحَّح هنا
update public.purchase_returns r set discount = 0
  from public.purchase_orders o
 where o.id = r.order_id and r.discount <> 0 and not (o.paid and o.payment_method is not distinct from 'balance');
