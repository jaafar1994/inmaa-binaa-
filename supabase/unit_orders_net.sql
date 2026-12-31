-- =====================================================================
--  تقرير الوحدات: مجموع أوامر الشراء بعد المرتجع (٣١ ديسمبر ٢٠٢٦)
--  للحسابات التي لا ترى تفاصيل الأوامر: المجموع نفسه الذي يراه غيرها. قراءة فقط، ولا يغيّر أي بيانات.
--  يمكن تشغيله أكثر من مرة. يُشغَّل بعد balance_pay_returns.sql و po_details_hide.sql
-- =====================================================================
do $$
declare d text := pg_get_functiondef('public.report_unit_orders(bigint,date,date)'::regprocedure);
begin
  if position('po_returns_value' in d) = 0 then
    if position('- coalesce(x.discount, 0) as v' in d) = 0 then raise exception 'NOT_FOUND in report_unit_orders'; end if;
    execute replace(d, '- coalesce(x.discount, 0) as v', '- coalesce(x.discount, 0) - po_returns_value(x.id) as v');
  end if;
end $$;
