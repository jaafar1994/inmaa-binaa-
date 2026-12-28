-- =====================================================================
--  اسم دور المالية (finance) المعروض صار «محاسب» — في النسخة الأسبوعية (واسمه في الموقع من js/i18n.js)
--  الاسم فقط: لا تتغير الصلاحيات ولا أدوار المستخدمين، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
do $$
declare d text := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
begin
  if position('when ''finance'' then ''محاسب''' in d) > 0 then return; end if;
  if position('when ''finance'' then ''المالية''' in d) = 0 then raise exception 'NOT_FOUND in bk_lbl'; end if;
  execute replace(d, 'when ''finance'' then ''المالية''', 'when ''finance'' then ''محاسب''');
end $$;
