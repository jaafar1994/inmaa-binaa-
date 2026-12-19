-- =====================================================================
--  دوران جديدان: مدير قسم العقار (property_manager) ومسؤول العقار (property_officer)
--  صلاحياتهما الافتراضية مثل "مشاهد فقط"، ويضبطها المدير من 🔐 الصلاحيات
--  (ومنها القسائم التي يراها هذا الحساب).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role add value if not exists 'property_manager';
alter type app_role add value if not exists 'property_officer';

-- اسم الدور بالعربي في النسخة الأسبوعية
do $$
declare d text;
begin
  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('''property_manager''' in d) = 0 then
    d := replace(d, 'when ''viewer'' then ''مشاهد فقط''',
                    'when ''viewer'' then ''مشاهد فقط'' when ''property_manager'' then ''مدير قسم العقار'' when ''property_officer'' then ''مسؤول العقار''');
    execute d;
  end if;
end $$;
