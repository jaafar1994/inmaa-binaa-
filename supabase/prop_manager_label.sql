-- =====================================================================
--  «مسؤول قسم العقار» صار «مدير قسم العقار» في الإشعارات والتذكيرات وملاحظات النيابة والنسخة الأسبوعية
--  (واسمه في الموقع من js/i18n.js). الاسم فقط: لا تتغير الصلاحيات، ودور «مسؤول العقار» يبقى باسمه.
--  يمكن تشغيله أكثر من مرة.
-- =====================================================================
do $$
declare f regprocedure; d text;
begin
  foreach f in array array['public.bk_lbl(text,text)', 'public.deputy_note(bigint,boolean)',
                           'public.pr_event_notify()', 'public.pr_waiting(bigint,uuid)']::regprocedure[] loop
    d := pg_get_functiondef(f);
    if position('مسؤول قسم العقار' in d) > 0 then
      execute replace(d, 'مسؤول قسم العقار', 'مدير قسم العقار');
    elsif position('مدير قسم العقار' in d) = 0 then
      raise exception 'NOT_FOUND in %', f;
    end if;
  end loop;
end $$;
