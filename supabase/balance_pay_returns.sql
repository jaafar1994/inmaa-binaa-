-- =====================================================================
--  الدفع من رصيدنا لدى المورد يطرح المرتجع
--  1) الدفع بعد المرتجع: يُسحب من الرصيد صافي الأمر بعد الخصم وبعد كل مرتجعاته.
--  2) المرتجع بعد الدفع من الرصيد: تعود قيمة المرتجع إلى الرصيد (تنقص حركة السحب نفسها، وتُزال إذا أُرجع كل المبلغ).
--  الأوامر المدفوعة بطرق أخرى لا تتأثر. لا يغيّر أي حركة سابقة، ويمكن تشغيله أكثر من مرة.
--  يُشغَّل بعد purchase_returns.sql و po_discount.sql
-- =====================================================================
create or replace function public.po_returns_value(p_order bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(l.quantity * l.unit_price), 0)
    from purchase_returns r join purchase_return_lines l on l.return_id = r.id where r.order_id = p_order
$$;
revoke execute on function public.po_returns_value(bigint) from public, anon, authenticated;

create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

select pg_temp.swap('public.set_payment(text,bigint,text,text,boolean)',
  '- coalesce(po.discount, 0) into total from purchase_order_lines',
  '- coalesce(po.discount, 0) - po_returns_value(po_id) into total from purchase_order_lines');

select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
$a$,
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
  -- أمر مدفوع من رصيد المورد: تعود قيمة هذا المرتجع إلى الرصيد
  if po.paid and po.payment_method = 'balance' then
    perform 1 from suppliers where id = po.supplier_id for update;
    select round(coalesce(sum(quantity * unit_price), 0), 3) into done from purchase_return_lines where return_id = r_id;
    delete from supplier_ledger where order_id = po.id and amount <= done;
    update supplier_ledger set amount = amount - done, notes = concat_ws(' — ', notes, 'بعد طرح المرتجع ' || r_no) where order_id = po.id;
  end if;
$a$);
