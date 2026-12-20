-- =====================================================================
--  طلبات الصيانة: مرحلة الموافقة بعد التسعير لـ "مسؤول قسم العقار" (الدور property_manager)
--  بدل "مسؤول العقار" (property_officer). يغيّر الصلاحية الافتراضية mprop والأسماء فقط.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
do $$
declare d text;
begin
  d := pg_get_functiondef('public.role_perm_default(text,text)'::regprocedure);
  if position('when p_key = ''mprop'' then p_role in (''property_officer'')' in d) > 0 then
    execute replace(d, 'when p_key = ''mprop'' then p_role in (''property_officer'')', 'when p_key = ''mprop'' then p_role in (''property_manager'')');
  end if;

  foreach d in array array[pg_get_functiondef('public.pr_event_notify()'::regprocedure), pg_get_functiondef('public.pr_remind(bigint,text)'::regprocedure)] loop
    if position('مسؤول قسم العقار' in d) = 0 then
      execute replace(replace(d, 'مسؤول العقار', 'مسؤول قسم العقار'), 'property officer', 'property department manager');
    end if;
  end loop;

  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('وافق مسؤول قسم العقار' in d) = 0 then
    d := replace(d, 'when ''prop_approved'' then ''وافق مسؤول العقار''', 'when ''prop_approved'' then ''وافق مسؤول قسم العقار''');
    d := replace(d, 'when ''prop_approve'' then ''وافق مسؤول العقار''', 'when ''prop_approve'' then ''وافق مسؤول قسم العقار''');
    d := replace(d, 'when ''prop_reject'' then ''رفض مسؤول العقار الطلب''', 'when ''prop_reject'' then ''رفض مسؤول قسم العقار الطلب''');
    d := replace(d, 'when ''prop_return'' then ''أعاد مسؤول العقار الطلب للتعديل''', 'when ''prop_return'' then ''أعاد مسؤول قسم العقار الطلب للتعديل''');
    execute d;
  end if;
end $$;
