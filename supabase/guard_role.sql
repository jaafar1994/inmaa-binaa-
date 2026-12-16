-- =====================================================================
--  دور جديد: حارس القسيمة (guard)
--  صلاحياته الافتراضية مثل "مشاهد فقط"، ويضبطها المدير من 🔐 الصلاحيات
--  (ومنها القسائم التي يراها هذا الحساب).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role add value if not exists 'guard';

-- اسم الدور بالعربي في النسخة الأسبوعية
do $$
declare d text;
begin
  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('''guard''' in d) = 0 then
    d := replace(d, 'when ''viewer'' then ''مشاهد فقط''',
                    'when ''viewer'' then ''مشاهد فقط'' when ''guard'' then ''حارس القسيمة''');
    execute d;
  end if;
end $$;
